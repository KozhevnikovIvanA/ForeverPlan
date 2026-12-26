"""Gear lookup for the Gather panel: the Python version of api/fp_gear.ps1 (standard library only).

Runs on the playing machine (fp_client.py): looks up the equipped items of the names the addon asks about in the
Battle.net profile API and returns GatherGear.lua. Answers are kept in gear_cache.json.
Item levels are not looked up here: the addon reads them in the game.
"""
import concurrent.futures, gzip, http.client, json, os, re, threading, time, urllib.parse

import ah_poll

OK_TTL, FRESH, ERR_TTL, KEEP = 24 * 3600, 600, 2 * 3600, 14 * 86400    # found: usable for a day, renewed after 10 min; not found; not asked about
PARALLEL, MAX_NAMES, PARSE_VER = 12, 250, 4                   # 12 at once stays under Blizzard's 100 a second; raise PARSE_VER when the parsing changes
CONNECT_S, ANSWER_S = 1.5, 6

STAT = {
    'STAMINA': 'sta', 'INTELLECT': 'int', 'SPIRIT': 'spi', 'STRENGTH': 'str', 'AGILITY': 'agi',
    'ARMOR': 'arm', 'BONUS_ARMOR': 'arm', 'EXTRA_ARMOR': 'arm', 'DEFENSE_SKILL': 'def', 'DEFENSE_SKILL_RATING': 'def', 'DEFENSE': 'def',
    'SPELL_DAMAGE': 'sp', 'SPELL_DAMAGE_DONE': 'sp', 'HEALING': 'heal', 'BONUS_HEALING': 'heal', 'SPELL_HEALING_DONE': 'heal',
    'ATTACK_POWER': 'ap', 'RANGED_ATTACK_POWER': 'ap', 'ATTACK_POWER_RATING': 'ap', 'MANA_REGENERATION': 'mp5', 'MANA_REGEN': 'mp5',
    'CRIT_RATING': 'crit', 'CRIT': 'crit', 'HIT_RATING': 'hit', 'HIT': 'hit',
    'SPELL_CRIT_RATING': 'scrit', 'SPELL_CRIT': 'scrit', 'SPELL_HIT_RATING': 'shit', 'SPELL_HIT': 'shit',
    'BONUS_STAT_SHADOW_DAMAGE_DONE': 'sch_shadow', 'BONUS_STAT_FIRE_DAMAGE_DONE': 'sch_fire', 'BONUS_STAT_FROST_DAMAGE_DONE': 'sch_frost',
    'BONUS_STAT_ARCANE_DAMAGE_DONE': 'sch_arcane', 'BONUS_STAT_NATURE_DAMAGE_DONE': 'sch_nature', 'BONUS_STAT_HOLY_DAMAGE_DONE': 'sch_holy',
    'DODGE_RATING': 'dodge', 'DODGE': 'dodge', 'PARRY_RATING': 'parry', 'PARRY': 'parry', 'BLOCK_RATING': 'block', 'BLOCK': 'block',
}
UNUSED = re.compile(r'RESISTANCE|_VS_|_SKILL|BLOCK_VALUE|HEALTH_REGEN|PENETRATION|EXPERTISE|PHYSICAL_DAMAGE', re.I)
BASE = {'stamina': 'sta', 'intellect': 'int', 'spirit': 'spi', 'strength': 'str', 'agility': 'agi', 'armor': 'arm'}


def add(s, k, v):
    s[k] = s.get(k, 0) + float(v)


def parse_text(s, t):
    """equip lines and enchant strings -> stats; what no pattern matches is ignored"""
    def f(rx):
        return re.search(rx, t, re.I)

    def val(m):
        return ''.join(g or '' for g in m.groups())
    if not t:
        return
    if m := f(r'healing done by up to (\d+) and damage done by up to (\d+)'):
        add(s, 'heal', m[1]); add(s, 'sp', m[2])
    elif m := f(r'damage and healing done by magical spells and effects by up to (\d+)'):
        add(s, 'sp', m[1]); add(s, 'heal', m[1])
    elif m := f(r'healing done by (?:spells and effects )?(?:by )?up to (\d+)'):
        add(s, 'heal', m[1])
    elif m := f(r'\+(\d+) (?:Spell Damage and Healing|Healing and Spell Damage|Spell Power)'):
        add(s, 'sp', m[1]); add(s, 'heal', m[1])
    elif m := f(r'\+(\d+) (?:Spell )?Healing|Healing (?:Power|Spells) \+(\d+)'):
        add(s, 'heal', val(m))
    elif m := f(r'\+(\d+) Spell Damage'):
        add(s, 'sp', m[1])
    if m := f(r'damage done by (Shadow|Fire|Frost|Arcane|Nature|Holy) spells and effects by up to (\d+)'):
        add(s, 'sch_' + m[1].lower(), m[2])
    if m := f(r'\+(\d+) (Shadow|Fire|Frost|Arcane|Nature) (?:Spell )?Damage'):
        add(s, 'sch_' + m[2].lower(), m[1])
    if m := f(r'(\d+) mana (?:per|every) 5 sec|Mana Regen(?:eration)? \+?(\d+)|\+(\d+) mana per 5'):
        add(s, 'mp5', val(m))
    if m := f(r'critical strike with spells by (\d+)%'):
        add(s, 'scrit', m[1])
    elif m := f(r'chance to get a critical strike by (\d+)%'):
        add(s, 'crit', m[1])
    if m := f(r'chance to hit with spells by (\d+)%'):
        add(s, 'shit', m[1])
    elif m := f(r'chance to hit by (\d+)%'):
        add(s, 'hit', m[1])
    if m := f(r'\+(\d+) (?:ranged )?Attack Power|Attack Power by (\d+)'):
        add(s, 'ap', val(m))
    if m := f(r'Defense \+(\d+)|\+(\d+) Defense|Defense by (\d+)'):
        add(s, 'def', val(m))
    for k, rx in (('dodge', r'dodge an attack by (\d+)%'), ('parry', r'parry an attack by (\d+)%'),
                  ('block', r'block attacks with a shield by (\d+)%'), ('sp', r'Damage Spells \+(\d+)')):
        if m := f(rx):
            add(s, k, m[1])
    for m in re.finditer(r'(Stamina|Intellect|Spirit|Strength|Agility|Armor) \+(\d+)', t, re.I):
        add(s, BASE[m[1].lower()], m[2])
    if m := f(r'^\+(\d+) (Stamina|Intellect|Spirit|Strength|Agility|Armor)$'):
        add(s, BASE[m[2].lower()], m[1])
    if m := f(r'\+(\d+) (?:to )?All Stats'):
        for k in ('sta', 'int', 'spi', 'str', 'agi'):
            add(s, k, m[1])


def typ(o, k):
    return ((o.get(k) or {}).get('type') or '')


def gear_stats(j, unknown):
    """one character's equipment answer -> the numbers the addon uses"""
    s, epics, ids, two, off, main = {}, [], [], False, False, None
    for it in j.get('equipped_items') or []:
        slot, inv = typ(it, 'slot'), typ(it, 'inventory_type')
        if slot in ('SHIRT', 'TABARD'):
            continue
        add(s, 'n', 1)
        q = typ(it, 'quality')
        if q in ('EPIC', 'LEGENDARY'):
            add(s, 'ep', 1); epics.append(str(it.get('name') or ''))
        elif q in ('RARE', 'UNCOMMON'):
            add(s, 'ra' if q == 'RARE' else 'un', 1)
        if inv == 'SHIELD':
            s['shield'] = 1
        iid = (it.get('item') or {}).get('id')
        if iid:
            ids.append(str(iid))
        if slot == 'MAIN_HAND':
            main, two = iid, two or inv == 'TWOHWEAPON'
        off = off or slot == 'OFF_HAND'
        add(s, 'arm', (it.get('armor') or {}).get('value') or 0)
        for st in it.get('stats') or []:
            ty, v, text = typ(st, 'type'), st.get('value') or 0, (st.get('display') or {}).get('display_string') or ''
            if st.get('is_negated'):
                continue
            if ty == 'SPELL_POWER':                          # Forever: spell power is damage and healing
                add(s, 'sp', v); add(s, 'heal', v)
            elif ty in STAT:
                add(s, STAT[ty], v)
            elif not UNUSED.search(ty):
                unknown[ty] = text
                parse_text(s, text)
        for x in it.get('spells') or []:
            parse_text(s, x.get('description') or '')
        for x in it.get('enchantments') or []:
            parse_text(s, x.get('display_string') or '')
    if two and not off and main:                             # a two-hander counts twice in the average item level
        ids.append(str(main))
    s['epics'], s['ids'] = ', '.join(epics[:8]), ','.join(ids)
    return {k: v for k, v in s.items() if v}


def quote(v):
    return '"' + re.sub(r'[\r\n]+', ' ', v.replace('\\', '\\\\').replace('"', '\\"')) + '"'


def to_lua(chars, now):
    out = ['-- Written by the ForeverPlan sync (sync/gear.py). Do not edit.', 'ForeverPlanGatherGear = { t = %d, chars = {' % now]
    for name in sorted(chars):
        e = chars[name]
        out.append('  [%s] = { %s },' % (quote(name), ', '.join('%s = %s' % (k, quote(e[k]) if isinstance(e[k], str) else '%.10g' % e[k]) for k in sorted(e))))
    return '\n'.join(out + ['} }', ''])


class Gear:
    def __init__(self, data_dir, poller, log):
        self.file, self.poller, self.log = os.path.join(data_dir, 'gear_cache.json'), poller, log
        self.lock, self.local = threading.Lock(), threading.local()

    def connect(self):
        """this thread's open connection. A new one for each request takes three times as long, and some of them hang."""
        c = getattr(self.local, 'c', None)
        if not c:
            u = urllib.parse.urlparse(self.poller.api)
            c = (http.client.HTTPSConnection if u.scheme == 'https' else http.client.HTTPConnection)(u.netloc, timeout=CONNECT_S)
            c.connect()
            c.sock.settimeout(ANSWER_S)
            self.local.c = c
        return c

    def fetch(self, name, token):
        """(HTTP status or 0, answer) of one character"""
        slug = urllib.parse.quote(re.sub(r'\s+', '-', name.strip()).lower(), safe='')
        path = '/profile/wow/character/%s/equipment?namespace=profile-forever-%s&locale=en_GB' % (slug, self.poller.region)
        code = 0
        for attempt in range(3):
            if code == 429:
                time.sleep(1)
            try:
                c = self.connect()
                c.request('GET', path, headers={'Authorization': 'Bearer ' + token, 'Accept-Encoding': 'gzip'})
                r = c.getresponse()
                code, body = r.status, r.read()
                if r.will_close:
                    self.drop()
                if code == 200:
                    return 200, json.loads(gzip.decompress(body) if r.headers.get('Content-Encoding') == 'gzip' else body)
            except (OSError, ValueError, EOFError, http.client.HTTPException):
                code = 0
                self.drop()
            if code not in (0, 429):
                break
        return code, None

    def drop(self):
        c, self.local.c = getattr(self.local, 'c', None), None
        if c:
            c.close()

    def lookup(self, names, ttl=OK_TTL):
        """(GatherGear.lua for these names and everyone asked about lately, how many were looked up); found less than ttl ago: not again"""
        with self.lock:
            now = int(time.time())
            chars = ah_poll.read_json(self.file, {})
            want = []
            for n in dict.fromkeys(x.strip() for x in names):
                if not n or len(n) > 60:
                    continue
                e = chars.get(n)
                if e:
                    e['asked'] = now
                    if now - e['t'] < (ttl if e['st'] == 200 else ERR_TTL) and e.get('v') == PARSE_VER:
                        continue
                if len(want) < MAX_NAMES:
                    want.append(n)
            ask = [n for n in want if re.search(r'[-\s]', n)]       # the API needs the surname too
            res, unknown, t0 = {n: (400, None) for n in want}, {}, time.time()
            if ask:
                token = self.poller.token()
                with concurrent.futures.ThreadPoolExecutor(PARALLEL) as pool:
                    res.update(zip(ask, pool.map(lambda n: self.fetch(n, token), ask)))
                    again = [n for n in ask if res[n][0] == 401]
                    if again:                                       # the token was withdrawn early
                        token = self.poller.token(force=True)
                        res.update(zip(again, pool.map(lambda n: self.fetch(n, token), again)))
            for n, (st, j) in res.items():
                if st in (0, 401, 403, 429) or st >= 500:               # not an answer about this character: ask again next time
                    continue
                chars[n] = dict(gear_stats(j, unknown) if st == 200 else {'err': {400: 'no surname in name', 404: 'not found'}.get(st, 'HTTP %d' % st)},
                                t=now, asked=now, st=st, v=PARSE_VER)
            chars = {n: e for n, e in chars.items() if now - e['asked'] < KEEP}
            ah_poll.write_atomic(self.file, json.dumps(chars).encode(), 0o600)
            if want:
                ok = sum(st == 200 for st, _ in res.values())
                self.log('gear: %d looked up in %.1f s, %d found' % (len(want), time.time() - t0, ok))
                bad = sorted({st for st, _ in res.values() if st not in (200, 400, 404)})
                if bad:
                    self.log('gear: some lookups failed (%s); they are asked again next time' % ', '.join('no connection' if b == 0 else 'HTTP %d' % b for b in bad))
            if unknown:
                self.log('gear: stat types not mapped: ' + '; '.join('%s (%s)' % x for x in sorted(unknown.items())))
            return to_lua(chars, now), len(want)
