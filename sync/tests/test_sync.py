"""python3 sync/tests/test_sync.py : the server, the poller and the Mac client together, against a fake Battle.net and fake game folders"""
import base64, gzip, hashlib, http.server, json, os, shutil, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TMP = tempfile.mkdtemp(prefix='fpsync')
os.environ['FP_DATA'], os.environ['FP_CLIENT_HOME'] = TMP + '/mini', TMP + '/clienthome'
sys.path[:0] = [ROOT + '/sync', ROOT + '/tools/fpdb']
import ah_poll, fp_client, fp_mini, fpdb, luasv, play

# ---- saved-data parser
s = 'A = {\n["a\\"b\\n"] = {1, 2.5, -3, true, "x\\195\\132", -- [3]\n},\n[5] = nil,\nk = false,\n}\nB = "s"\n'
v = luasv.loads(s)
assert v['A']['a"b\n'][:4] == [1, 2.5, -3, True] and v['A']['k'] is False and 5 not in v['A'] and v['B'] == 's', v
assert luasv.loads('X = ' + luasv.dumps({'a': [1, {'b': 'q"\n\\'}], 7: -1.5, 'n': None}))['X'] == {'a': [1, {'b': 'q"\n\\'}], 7: -1.5}
for cut in ('A = {', 'A = {1, "x', 'A = os.exit()'):
    try:
        luasv.loads(cut)
        raise SystemExit('accepted: ' + cut)
    except luasv.SVError:
        pass

# ---- poller against a fake Battle.net
LM = {'v': 'Sat, 26 Dec 2026 20:13:26 GMT'}
hits = []
GEAR = {'equipped_items': [
    {'item': {'id': 11}, 'slot': {'type': 'MAIN_HAND'}, 'inventory_type': {'type': 'TWOHWEAPON'}, 'quality': {'type': 'EPIC'}, 'name': 'The "Staff"',
     'stats': [{'type': {'type': 'INTELLECT'}, 'value': 20}, {'type': {'type': 'SPELL_POWER'}, 'value': 30}], 'enchantments': [{'display_string': 'Healing Spells +55'}]},
    {'item': {'id': 12}, 'slot': {'type': 'HEAD'}, 'inventory_type': {'type': 'HEAD'}, 'quality': {'type': 'RARE'}, 'name': 'Hat', 'armor': {'value': 70},
     'spells': [{'description': 'Equip: Restores 4 mana per 5 sec.'}]}]}


class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do_POST(self):
        self.rfile.read(int(self.headers['Content-Length'] or 0))        # unread, macOS may reset the connection
        ok = 'Basic ' + base64.b64encode(b'a' * 32 + b':' + b'b' * 32).decode() == self.headers['Authorization']
        self.send_response(200 if ok else 401); self.end_headers(); self.wfile.write(b'{"access_token":"T","expires_in":86400}')

    def do_GET(self):
        hits.append(self.path)
        assert self.headers['Authorization'] == 'Bearer T'
        if '/profile/' in self.path:
            found = self.path.startswith('/profile/wow/character/ann-lee/equipment?namespace=profile-forever-eu')
            self.send_response(200 if found else 404); self.end_headers()
            self.wfile.write(json.dumps(GEAR).encode() if found else b'{}'); return
        if self.headers.get('If-Modified-Since') == LM['v']:
            self.send_response(304); self.end_headers(); return
        self.send_response(200); self.send_header('Last-Modified', LM['v']); self.end_headers()
        self.wfile.write(json.dumps({'auctions': [{'id': 1 if 'commod' in self.path else 2, 'item': {'id': 13510}, 'quantity': 2, 'unit_price': 5, 'time_left': 'LONG'}]}).encode())


bnet = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Fake)
threading.Thread(target=bnet.serve_forever, daemon=True).start()
api = 'http://127.0.0.1:%d' % bnet.server_port
os.makedirs(fp_mini.DATA)
open(fp_mini.p('client_key.txt'), 'w').write('client id: ' + 'a' * 32 + '\nclient secret: ' + 'b' * 32)
pol = ah_poll.Poller(fp_mini.DATA, lambda m: None, api=api, token_url=api + '/token')
assert sorted(os.path.basename(f) for f in pol.poll())[0] == 'commodities_20261226-201326.json.gz'
assert pol.poll() == [] and len(hits) == 8
LM['v'] = 'Sat, 26 Dec 2026 21:13:26 GMT'
assert len(pol.poll()) == 4

# ---- server
open(fp_mini.p('sync_token.txt'), 'w').write('secret-token\n')
mini = fp_mini.Handler.mini = fp_mini.Mini()
srv = fp_mini.ThreadingHTTPServer(('127.0.0.1', 0), fp_mini.Handler)
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = 'http://127.0.0.1:%d' % srv.server_port


def req(path, token='secret-token', body=None):
    try:
        return urllib.request.urlopen(urllib.request.Request(url + path, data=body, headers={'Authorization': 'Bearer ' + token})).status
    except urllib.error.HTTPError as e:
        return e.code


assert req('/v1/status', 'wrong') == 401 and req('/v1/status') == 200
assert req('/v1/file?client=mac&name=../../sync/play.py') == 404 and req('/v1/manifest?client=../x') == 400
assert req('/v1/push?client=pc', body=gzip.compress(b'ForeverPlanDB = {\n["sales"] = {')) == 400     # half-written file
assert req('/v1/raw?client=pc&name=../../x.json.gz', body=gzip.compress(b'{}')) == 400
assert req('/v1/push?client=pc', body=b'not gzip') == 400

# ---- pairing: the right code works once
code = fp_mini.pair()
def denied(c):
    try:
        fp_client.get_token(url, c, 0)
    except SystemExit:
        return True
assert denied('nope') and fp_client.get_token(url, code, 0) == 'secret-token' and denied(code)
code = fp_mini.pair()
for _ in range(fp_mini.PAIR_TRIES):
    mini.pair('x')
assert denied(code)

# ---- two machines
now = int(time.time())


def game(name, sv):
    g = '%s/%s/_forever_' % (TMP, name)
    os.makedirs(g + '/WTF/Account/A/SavedVariables'); shutil.copytree(ROOT + '/addon/ForeverPlan', g + '/Interface/AddOns/ForeverPlan')
    f = g + '/WTF/Account/A/SavedVariables/ForeverPlan.lua'
    open(f, 'w').write('ForeverPlanDB = ' + luasv.dumps(sv) + '\n')
    os.utime(f, (now - 60, now - 60))
    return g


mail = lambda dt, money, subj='Auction successful: Flask (3)', **k: dict({'t': now - 5000 + dt, 'subj': subj, 'bid': 100, 'cut': 5, 'dep': 2, 'money': money, 'type': 'seller', 'item': 'Flask', 'char': 'Evan-'}, **k)
pc = {'sales': [mail(0, 97), mail(2, 0), mail(900, 97, 'Auction successful: Belt')], 'posts': [{'t': now - 100, 'id': 5, 'q': 1, 'p': 9}], 'crafts': [],
      'wealth': ['%d|500|0|1:2' % now], 'chars': {'Evan-': {'time': now, 'recipes': {'Alchemy': {'time': now, 'list': {17637: {'name': 'Flask', 'learned': True}}}}}},
      'sync': {'t': {'trade': now}, 'out': {'trade': {'floors': {13510: 7}}}}, '_pk_log': '2026-12-26 20:00:00 buy 13468 x2 @700\x01x'}
mac = {'client': {'record': False, 'id': 'mac'}, 'sales': [mail(4, 0), mail(1500, 97, 'Auction successful: Oil')], 'posts': [{'t': now - 50, 'id': 6, 'q': 1, 'p': 9}, {'t': now - 100, 'id': 5, 'q': 1, 'p': 9, 'src': 'pc'}],
       'chars': {'Evan-': {'time': now}}, 'scans': {'x': {'time': 1}}}
games = {'pc': game('pc', pc), 'mac': game('mac', mac)}
running = [False]
fp_client.wow_running = lambda: running[0]
fp_client.log = lambda m: None


def client(name):
    home = TMP + '/home_' + name
    os.makedirs(home, exist_ok=True)
    fp_client.CONF, fp_client.STATE = home + '/client.json', home + '/state.json'
    fp_client.save(fp_client.CONF, {'server': url, 'token': 'secret-token', 'name': name, 'game': games[name]})
    return fp_client.Client()


client('pc').once(); client('mac').once(); client('pc').once()
toc = [x.strip() for x in open(os.path.join(games['mac'], 'Interface/AddOns/ForeverPlan/ForeverPlan.toc')) if x.strip() and x[0] != '#']
missing = [x for x in toc if not os.path.exists(os.path.join(games['mac'], 'Interface/AddOns/ForeverPlan', x))]
assert not missing, missing                               # the game reports an error for every listed file that isn't there
got = {n: luasv.load(games[n] + '/Interface/AddOns/ForeverPlan/SyncData.lua')['ForeverPlan_Sync'] for n in games}
assert [m['subj'] for m in got['mac']['sales']] == ['Auction successful: Belt'], got['mac']['sales']
assert [m['subj'] for m in got['pc']['sales']] == ['Auction successful: Oil'], got['pc']['sales']
assert [p['id'] for p in got['mac']['posts']] == [5] and [p['id'] for p in got['pc']['posts']] == [6]           # nothing comes back to its source
assert got['mac']['set']['trade']['v'] == {'floors': {13510: 7}} and not got['pc']['set']
assert got['mac']['chars']['Evan']['recipes']['Alchemy']['list'][17637]['name'] == 'Flask'

# ---- gear lookup: names in the saved data -> GatherGear.lua; answers are kept, unknown characters too
key = open(fp_mini.p('client_key.txt')).read()
os.remove(fp_mini.p('client_key.txt'))
gearfile = games['mac'] + '/Interface/AddOns/ForeverPlan/GatherGear.lua'
sv = client('mac').saved_file()
mac['gather'] = {'gearReq': 'Ann-Lee;No-Body;Single'}
open(sv, 'w').write('ForeverPlanDB = ' + luasv.dumps(mac) + '\n'); os.utime(sv, (now - 50, now - 50))
Real = ah_poll.Poller
ah_poll.Poller = lambda d, log: Real(d, log, api=api, token_url=api + '/token')
c = client('mac'); c.look_up(); assert 'chars' not in open(gearfile).read()                          # no key yet: nothing breaks
assert req('/v1/key?client=mac', body=key.replace('b', 'c').encode()) == 400 and not os.path.exists(fp_mini.p('client_key.txt'))
os.makedirs(fp_client.HOME, exist_ok=True)
fp_client.ask = lambda text, hidden: ('b' if hidden else 'a') * 32
fp_client.key(c)
assert open(fp_mini.p('client_key.txt')).read() == key.rstrip() + '\n' == open(fp_client.HOME + '/client_key.txt').read()
hits.clear(); c = client('mac'); c.look_up()
g = luasv.load(gearfile)['ForeverPlanGatherGear']['chars']
assert {k: g['Ann-Lee'][k] for k in ('st', 'n', 'ep', 'ra', 'int', 'sp', 'heal', 'mp5', 'arm', 'ids', 'epics')} == {
    'st': 200, 'n': 2, 'ep': 1, 'ra': 1, 'int': 20, 'sp': 30, 'heal': 85, 'mp5': 4, 'arm': 70, 'ids': '11,12,11', 'epics': 'The "Staff"'}, g
assert g['No-Body']['st'] == 404 and g['Single']['st'] == 400 and len(hits) == 2
c.gear_stamp = None; c.look_up(); assert len(hits) == 2                                              # everything known already
cache = json.load(open(c.gear.file)); cache['Ann-Lee']['t'] -= 700; json.dump(cache, open(c.gear.file, 'w'))
c.gear_stamp = None; c.look_up(); assert len(hits) == 3                                              # older than 10 minutes: renewed

# ---- the merged database
assert mini.ingest_market() == 'ok'
db = fpdb.connect(fp_mini.p('db', 'fp.sqlite'))
assert db.execute('SELECT COUNT(*), SUM(money) FROM my_sale').fetchone() == (3, 291)
assert db.execute('SELECT COUNT(*) FROM my_post').fetchone()[0] == 2 and db.execute('SELECT item_id, qty FROM my_buy').fetchall() == [(13468, 2)]
assert db.execute("SELECT COUNT(*) FROM observation WHERE source='ingame_scan'").fetchone()[0] == 0              # the Mac is a reader
assert db.execute("SELECT COUNT(*) FROM observation WHERE source LIKE 'api%'").fetchone()[0] == 4
# an older snapshot from the PC's archive: the auction tables are rebuilt in time order
old = gzip.compress(json.dumps({'auctions': [{'id': 1, 'item': {'id': 13510}, 'quantity': 9, 'unit_price': 5, 'time_left': 'LONG'}]}).encode())
assert req('/v1/raw?client=pc&name=commodities_20261226-191326.json.gz', body=old) == 200
assert 'waiting' in mini.ingest_market()
mini.last_raw = 0
assert mini.ingest_market() == 'ok'
assert db.execute('SELECT qty, first_obs<last_obs FROM auction WHERE auction_id=1').fetchone()[0] == 9
db.close()

# ---- addon updates: nothing while WoW runs, never over a hand-made change, otherwise all files
f = games['mac'] + '/Interface/AddOns/ForeverPlan/Gear.lua'
c = client('mac'); c.pull()
real = mini.addon_files
new = dict(real()); src = open(ROOT + '/addon/ForeverPlan/Gear.lua', 'rb').read()
open(f, 'wb').write(b'-- old version'); c.s['addon']['Gear.lua'] = hashlib.sha256(b'-- old version').hexdigest()
running[0] = True; c.pull(); assert open(f, 'rb').read() == b'-- old version' and c.s['waiting']
running[0] = False; c.pull(); assert open(f, 'rb').read() == src
open(f, 'wb').write(b'-- my change'); c.pull(); assert open(f, 'rb').read() == b'-- my change' and c.s['held'] == ['Gear.lua']
running[0] = True; c.pull(adopt=True); assert c.s['waiting'] and not c.s['held']       # adopted now, installed once WoW closes
running[0] = False; c.pull(); assert open(f, 'rb').read() == src
shutil.rmtree(TMP)
print('sync: ok')
