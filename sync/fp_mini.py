#!/usr/bin/env python3
"""ForeverPlan home server for the Mac mini (standard library only; macOS's own python3 is enough).

  python3 sync/fp_mini.py setup      make the sync token, start at login, print a one-time code for the other machines
  python3 sync/fp_mini.py key        ask for the Battle.net key in a window on this Mac, and check it
  python3 sync/fp_mini.py pair       a new one-time code for another machine
  python3 sync/fp_mini.py run        run in the foreground
  python3 sync/fp_mini.py status     what it is doing
  python3 sync/fp_mini.py uninstall  stop it (keeps all data)

It 1) polls the auction house every 5 minutes, 2) receives each machine's saved data and merges it into one database,
3) hands every machine the other one's records, fresh market prices and the current addon. See sync/README.md.
Only this process writes the databases. The machines send files to it, so a database is never opened over the network.
"""
import argparse, gzip, hashlib, hmac, io, json, logging, logging.handlers, os, plistlib, re, secrets, shutil
import socket, sqlite3, subprocess, sys, threading, time, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path[:0] = [HERE, os.path.join(REPO, 'tools', 'fpdb')]
import ah_poll, fpdb, luasv, pack, play

PORT = 8765
DATA = os.path.expanduser(os.environ.get('FP_DATA', '~/ForeverPlanData'))
LABEL = 'local.foreverplan.mini'
PLIST = os.path.expanduser('~/Library/LaunchAgents/%s.plist' % LABEL)
POLL_S, MARKET_S, PULL_S, QUIET_S, KEEP_PUSHES = 300, 3 * 3600, 1800, 600, 30
PAIR_S, PAIR_TRIES = 3600, 10
MAX_BODY = 80 << 20
MAX_SV = 200 << 20
CLIENT = re.compile(r'[a-z0-9_-]{1,20}')
NOT_SHIPPED = {'Market.lua', 'SyncData.lua', 'GatherGear.lua'}      # written per machine, not taken from git
log = logging.getLogger('fp')


def p(*a):
    return os.path.join(DATA, *a)


def sha(b):
    return hashlib.sha256(b).hexdigest()


class Mini:
    def __init__(self):
        for d in ('raw', 'inbox', 'out', 'db'):
            os.makedirs(p(d), mode=0o700, exist_ok=True)
        os.chmod(DATA, 0o700)
        self.play_lock, self.pair_lock = threading.Lock(), threading.Lock()
        self.wake = threading.Event()
        self.last_raw = 0            # last time a machine uploaded an old snapshot
        self.market_t = 0
        self.info = {'started': int(time.time())}
        self.addon, self.addon_t = {}, 0
        self.poller = ah_poll.Poller(DATA, log.info)

    # ---------------------------------------------------------------- requests
    def token(self):
        with open(p('sync_token.txt')) as f:
            return f.read().strip()

    def pair(self, code):
        """the sync token, once, for the right one-time code (made by "setup" or "pair", valid for an hour)"""
        with self.pair_lock:
            c = ah_poll.read_json(p('pair.json'), {})
            if not c or time.time() > c['until'] or c['tries'] >= PAIR_TRIES:
                return None
            if not hmac.compare_digest(code.encode('utf-8', 'replace'), c['code'].encode()):
                c['tries'] += 1
                ah_poll.write_atomic(p('pair.json'), json.dumps(c).encode(), 0o600)
                return None
            os.remove(p('pair.json'))
            return self.token()

    def push(self, client, body, tz, version=''):
        """one machine's ForeverPlan.lua (gzip)"""
        text = gzip.GzipFile(fileobj=io.BytesIO(body)).read(MAX_SV + 1)
        if len(text) > MAX_SV:
            raise ValueError('saved data too large')
        d = luasv.loads(text.decode('utf-8', 'replace')).get('ForeverPlanDB')     # raises on a half-written file
        if not isinstance(d, dict):
            raise ValueError('no ForeverPlanDB in the file')
        folder = p('inbox', client)
        name = time.strftime('%Y%m%d-%H%M%S', time.gmtime()) + '.lua.gz'
        ah_poll.write_atomic(os.path.join(folder, name), body, 0o600)
        for old in sorted(os.listdir(folder))[:-KEEP_PUSHES]:
            os.remove(os.path.join(folder, old))
        with self.play_lock:
            db = play.connect(p('db', 'play.sqlite'))
            try:
                added = play.ingest(db, client, d, tz=tz)
                db.execute('INSERT INTO push VALUES (?,?,?,?,?,?)', (client, int(time.time()), len(text), sha(text), added, str(d.get('version') or version)))
                db.execute('INSERT INTO client VALUES (?,?,?) ON CONFLICT(client) DO UPDATE SET seen=excluded.seen', (client, int(time.time()), ''))
                db.commit()
                for (c,) in db.execute('SELECT client FROM client').fetchall():
                    self.write_out(db, c)
            finally:
                db.close()
        log.info('%s: %d KB of saved data, %d new or changed records', client, len(text) // 1024, added)
        self.wake.set()
        return {'added': added}

    def write_out(self, db, client):
        ah_poll.write_atomic(p('out', client, 'SyncData.lua'), play.export(db, client).encode(), 0o600)

    def data_file(self, client, name):
        f = p('out', client, 'SyncData.lua') if name == 'SyncData.lua' else p('out', 'Market.lua')
        if name == 'SyncData.lua' and not os.path.exists(f):
            with self.play_lock:
                db = play.connect(p('db', 'play.sqlite'))
                try:
                    db.execute('INSERT OR IGNORE INTO client VALUES (?,?,?)', (client, int(time.time()), ''))
                    db.commit()
                    self.write_out(db, client)
                finally:
                    db.close()
        if not os.path.exists(f):
            return None
        with open(f, 'rb') as h:
            return h.read()

    def addon_files(self):
        """{name: sha256} of the addon in this checkout, as committed"""
        if time.time() - self.addon_t > 60:
            folder = os.path.join(REPO, 'addon', 'ForeverPlan')
            names = subprocess.run(['git', '-C', REPO, 'ls-files', 'addon/ForeverPlan'], capture_output=True, text=True, timeout=30).stdout.split('\n')
            out = {}
            for n in (os.path.basename(x) for x in names if x):
                if re.fullmatch(r'[\w.-]+\.(lua|toc|xml)', n) and n not in NOT_SHIPPED and os.path.exists(os.path.join(folder, n)):
                    with open(os.path.join(folder, n), 'rb') as f:
                        out[n] = sha(f.read())
            self.addon, self.addon_t = out, time.time()
        return self.addon

    def raw_names(self):
        return sorted(f for d in os.listdir(p('raw')) if re.fullmatch(r'\d{8}', d) for f in os.listdir(p('raw', d)) if ah_poll.RAW_NAME.match(f))

    def put_raw(self, name, body):
        """an old snapshot from the Windows poller's archive"""
        m = ah_poll.RAW_NAME.match(name)
        if not m:
            raise ValueError('bad snapshot name')
        json.loads(gzip.decompress(body))
        f = p('raw', m.group(1), name)
        if not os.path.exists(f):
            ah_poll.write_atomic(f, body)
        self.last_raw = time.time()

    def status(self):
        s = dict(self.info, now=int(time.time()), clients={}, snapshots=len(self.raw_names()))
        with self.play_lock:
            db = play.connect(p('db', 'play.sqlite'))
            try:
                for c, t, v in db.execute('SELECT client, MAX(t), version FROM push GROUP BY client'):
                    s['clients'][c] = {'last_push': t, 'addon': v}
            finally:
                db.close()
        return s

    # ---------------------------------------------------------------- background work
    def pull_code(self):
        """follow GitHub main, only when this checkout is on main and unchanged"""
        def git(*a):
            return subprocess.run(['git', '-C', REPO] + list(a), capture_output=True, text=True, timeout=120)
        if git('rev-parse', '--abbrev-ref', 'HEAD').stdout.strip() != 'main' or git('status', '--porcelain', '-uno').stdout.strip():
            return
        old = git('rev-parse', 'HEAD').stdout
        r = git('pull', '--ff-only', '-q', 'origin', 'main')
        if r.returncode:
            raise RuntimeError('git pull: ' + (r.stderr.strip().split('\n') or ['?'])[-1])
        new = git('rev-parse', 'HEAD').stdout
        if new != old:
            self.addon_t = 0
            log.info('code updated to %s', new[:7])
            if git('diff', '--name-only', old.strip(), new.strip(), '--', 'sync', 'tools').stdout.strip() and os.environ.get('FP_SERVICE'):
                log.info('restarting with the new code')
                os._exit(0)                          # launchd starts it again

    def ingest_market(self):
        """new raw snapshots -> fp.sqlite. Old snapshots arriving late mean the auction tables are rebuilt in order,
        as long as nothing is packed yet; after that they are left out."""
        if time.time() - self.last_raw < QUIET_S:
            return 'waiting for the snapshot archive to finish uploading'
        db = fpdb.connect(p('db', 'fp.sqlite'))
        try:
            db.execute('PRAGMA busy_timeout=60000')
            packed = pack.has_packs(db)
            for src, key in (('api_commodities', 'commodities_'), ('api_items', 'items_')):
                last = db.execute('SELECT MAX(taken_at) FROM observation WHERE source=?', (src,)).fetchone()[0]
                have = {os.path.basename(r[0]) for r in db.execute('SELECT file FROM observation WHERE source=?', (src,))}
                late = [f for f in self.raw_names() if f.startswith(key) and f not in have and last and fpdb.file_time(f) < last]
                if late and not packed:
                    log.info('%d older snapshots arrived: rebuilding the auction tables from the raw files', len(late))
                    for t in ('auction', 'auction_change', 'auction_dup', 'auction_gap', 'item_hour', 'variant'):
                        db.execute('DELETE FROM ' + t)
                    db.execute("DELETE FROM observation WHERE source LIKE 'api_%'")
                    db.commit()
                    break
            fpdb.ingest_api(db, p('raw'), log=lambda m: log.debug(m))
            self.ingest_neutral()
            for c in sorted(os.listdir(p('inbox'))):
                files = sorted(os.listdir(p('inbox', c)))
                if files and self.info.get('catalog_' + c) != files[-1]:
                    with gzip.open(p('inbox', c, files[-1]), 'rt', encoding='utf-8', errors='replace') as f:
                        fpdb.ingest_sv(db, luasv.loads(f.read())['ForeverPlanDB'], log=lambda m: None, activity=False)
                    self.info['catalog_' + c] = files[-1]
            with self.play_lock:
                pl = play.connect(p('db', 'play.sqlite'))
                try:
                    play.fill_activity(pl, db)
                finally:
                    pl.close()
        finally:
            db.close()
        return 'ok'

    def ingest_neutral(self):
        """the neutral house, in a database of its own so that its prices never mix with ours"""
        db = fpdb.connect(p('db', 'neutral.sqlite'))
        try:
            fpdb.ingest_api(db, p('raw'), log=lambda m: log.debug(m), prefix='neutral_')
        finally:
            db.close()

    def tidy(self):
        """pack finished auctions and check a day of downloads against the packed data; then, where config.json allows it,
        delete checked downloads. config.json: {"pack": true, "keep_raw_days": 14}"""
        cfg = ah_poll.read_json(p('config.json'), {})
        if not cfg.get('pack') or time.time() - self.last_raw < QUIET_S:
            return
        for name in ('fp.sqlite', 'neutral.sqlite'):
            f = p('db', name)
            for args in ([], ['--verify', p('raw')]):
                r = subprocess.run(['nice', '-n', '10', sys.executable, os.path.join(REPO, 'tools', 'fpdb', 'pack.py'), f] + args,
                                   capture_output=True, text=True, timeout=6 * 3600)
                out = r.stdout.strip()
                if out and not out.startswith('0 of 0 '):
                    log.info('%s: %s', name, out.replace('\n', '; '))
                if r.returncode:
                    raise RuntimeError('packing %s: %s' % (name, (r.stderr.strip() or out)[-300:]))
            if cfg.get('keep_raw_days'):
                self.prune(f, max(4, int(cfg['keep_raw_days'])))

    def prune(self, f, days):
        """delete downloads older than this, but only those that were rebuilt exactly from the packed data"""
        db, n = fpdb.connect(f), 0
        try:
            for (rel,) in db.execute('SELECT file FROM observation WHERE verified=2 AND taken_at<?', (time.time() - days * 86400,)):
                if os.path.exists(p('raw', rel)):
                    os.remove(p('raw', rel))
                    n += 1
        finally:
            db.close()
        for d in os.listdir(p('raw')):
            if os.path.isdir(p('raw', d)) and not os.listdir(p('raw', d)):
                os.rmdir(p('raw', d))
        if n:
            log.info('deleted %d downloads older than %d days; the database can rebuild them', n, days)

    def known_raw(self):
        """names of all snapshots this Mac has, as files or only in the databases"""
        names = set(self.raw_names())
        for name in ('fp.sqlite', 'neutral.sqlite'):
            if os.path.exists(p('db', name)):
                db = sqlite3.connect(p('db', name), timeout=60)
                try:
                    names |= {os.path.basename(r[0]) for r in db.execute("SELECT file FROM observation WHERE source LIKE 'api_%'")}
                finally:
                    db.close()
        return sorted(names)

    def build_market(self):
        """Market.lua from the last 72 snapshots, with the recipes known on any machine"""
        if len([f for f in self.raw_names() if f.startswith('items_')]) < 6:
            return False
        rec = {}
        with self.play_lock:
            pl = play.connect(p('db', 'play.sqlite'))
            try:
                for k, body in pl.execute("SELECT k, body FROM state WHERE k LIKE 'recipes|%' ORDER BY t"):
                    v = play.untag(json.loads(body))
                    rec[k.split('|')[2]] = {'list': dict((str(i), r) for i, r in luasv.items(v.get('list')))}
            finally:
                pl.close()
        ah_poll.write_atomic(p('out', 'learned.json'), json.dumps({'ForeverPlanDB': {'items': {}, 'chars': {'Evan-': {'recipes': rec}}}}).encode())
        tmp = p('out', 'Market.lua.new')
        r = subprocess.run(['nice', '-n', '10', sys.executable, os.path.join(REPO, 'tools', 'mkmarket5.py'), '--raw', p('raw'), '--sv', p('out', 'learned.json'),
                            '--plan', os.path.join(REPO, 'addon', 'ForeverPlan', 'Plan.lua'), '--out', tmp], capture_output=True, text=True, timeout=3600)
        if r.returncode:
            raise RuntimeError('Market.lua: ' + r.stderr.strip()[-300:])
        os.replace(tmp, p('out', 'Market.lua'))
        log.info('Market.lua rebuilt: %s', r.stdout.strip().split('\n')[-1])
        return True

    def poll_loop(self):
        last_pull = 0
        while True:
            for name, job in (('poll', self.poller.poll), ('code', self.pull_code)):
                if name == 'code' and time.time() - last_pull < PULL_S:
                    continue
                if name == 'code':
                    last_pull = time.time()
                try:
                    new = job()
                    self.info[name] = {'ok': int(time.time())}
                    if new:
                        self.wake.set()
                except Exception as e:
                    self.info[name] = dict(self.info.get(name) or {}, error=str(e)[:300], error_t=int(time.time()))
                    log.error('%s: %s', name, e)
            time.sleep(POLL_S)

    def work_loop(self):
        while True:
            self.wake.wait(timeout=QUIET_S)
            self.wake.clear()
            try:
                self.info['database'] = {'t': int(time.time()), 'state': self.ingest_market()}
                newest = max([os.path.getmtime(p('raw', ah_poll.RAW_NAME.match(f).group(1), f)) for f in self.raw_names()[-400:]] or [0])
                if self.info['database']['state'] == 'ok' and time.time() - self.market_t > MARKET_S and newest > self.market_t and self.build_market():
                    self.market_t = time.time()
                    self.info['market'] = int(self.market_t)
                if self.info['database']['state'] == 'ok':
                    self.tidy()
            except Exception as e:
                self.info['database'] = {'t': int(time.time()), 'error': str(e)[:300]}
                log.exception('database work failed')


class Handler(BaseHTTPRequestHandler):
    server_version, sys_version, protocol_version = 'ForeverPlan', '', 'HTTP/1.1'
    timeout = 60
    mini = None

    def log_message(self, *a):
        pass

    def reply(self, code, body=b'', etag=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Length', str(len(body)))
        if etag:
            self.send_header('X-Sha256', etag)
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self, method):
        try:
            u = urllib.parse.urlsplit(self.path)
            q = dict(urllib.parse.parse_qsl(u.query))
            n = int(self.headers.get('Content-Length') or 0)
            if (method, u.path) == ('POST', '/v1/pair'):
                self.close_connection = True
                t = self.mini.pair(self.rfile.read(max(0, min(n, 100))).decode('utf-8', 'replace').strip())
                log.info('pairing: %s', 'done' if t else 'refused')
                return self.reply(200, {'token': t}) if t else self.reply(403, {'error': 'wrong, used or expired code'})
            sent = (self.headers.get('Authorization') or '').encode('utf-8', 'replace')
            if not hmac.compare_digest(sent, ('Bearer ' + self.mini.token()).encode()):
                self.close_connection = True
                return self.reply(401, {'error': 'wrong sync token'})
            if n < 0 or n > MAX_BODY:
                self.close_connection = True
                return self.reply(413, {'error': 'too large'})
            body = self.rfile.read(n)
            client = q.get('client', '')
            if u.path != '/v1/status' and not CLIENT.fullmatch(client):
                return self.reply(400, {'error': 'client name missing'})
            if (method, u.path) == ('GET', '/v1/status'):
                return self.reply(200, self.mini.status())
            if (method, u.path) == ('POST', '/v1/push'):
                return self.reply(200, self.mini.push(client, body, max(-50400, min(50400, int(q.get('tz', '0'))))))
            if (method, u.path) == ('GET', '/v1/manifest'):
                out = {}
                for name in ('SyncData.lua', 'Market.lua'):
                    b = self.mini.data_file(client, name)
                    if b is not None:
                        out[name] = sha(b)
                return self.reply(200, {'data': out, 'addon': self.mini.addon_files()})
            if (method, u.path) == ('GET', '/v1/file'):
                name = q.get('name', '')
                if name in ('SyncData.lua', 'Market.lua'):
                    b = self.mini.data_file(client, name)
                elif name in self.mini.addon_files():
                    with open(os.path.join(REPO, 'addon', 'ForeverPlan', name), 'rb') as f:
                        b = f.read()
                else:
                    b = None
                return self.reply(404, {'error': 'no such file'}) if b is None else self.reply(200, b, sha(b))
            if (method, u.path) == ('POST', '/v1/key'):
                save_key(body.decode())
                return self.reply(200, {'ok': True})
            if (method, u.path) == ('GET', '/v1/raw'):
                return self.reply(200, '\n'.join(self.mini.known_raw()).encode())
            if (method, u.path) == ('POST', '/v1/raw'):
                self.mini.put_raw(q.get('name', ''), body)
                return self.reply(200, {'ok': True})
            return self.reply(404, {'error': 'unknown address'})
        except (ValueError, OSError, EOFError) as e:
            log.warning('%s %s: %s', method, self.path.split('?')[0], e)
            self.close_connection = True
            try:
                self.reply(400, {'error': str(e)[:200]})
            except OSError:
                pass

    def do_GET(self):
        self.handle_any('GET')

    def do_POST(self):
        self.handle_any('POST')


def run(port=PORT):
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    fmt = logging.Formatter('%(asctime)s %(message)s', '%Y-%m-%d %H:%M:%S')
    for h in (logging.handlers.RotatingFileHandler(p('mini.log'), maxBytes=2 << 20, backupCount=3), logging.StreamHandler()):
        h.setFormatter(fmt)
        log.addHandler(h)
    log.setLevel(logging.INFO)
    Handler.mini = m = Mini()
    ThreadingHTTPServer.request_queue_size = 64      # the default of 5 can refuse connections while the database work keeps Python busy
    srv = ThreadingHTTPServer(('0.0.0.0', port), Handler)
    srv.daemon_threads = True
    for loop in (m.poll_loop, m.work_loop):
        threading.Thread(target=loop, daemon=True).start()
    m.wake.set()
    log.info('running on port %d, data in %s', port, DATA)
    srv.serve_forever()


def lan_name():
    r = subprocess.run(['scutil', '--get', 'LocalHostName'], capture_output=True, text=True) if shutil.which('scutil') else None
    return (r.stdout.strip() + '.local') if r and r.stdout.strip() else socket.gethostname()


def ask(text, hidden):
    """one value, in a window on this Mac (never printed)"""
    r = subprocess.run(['osascript', '-e', 'text returned of (display dialog "%s" default answer "" with title "ForeverPlan"%s giving up after 1800)'
                        % (text, ' with hidden answer' if hidden else '')], capture_output=True, text=True)
    if r.returncode or not r.stdout.strip():
        sys.exit('nothing was entered')
    return r.stdout.strip()


def save_key(text):
    """keep the Battle.net key, once Battle.net has accepted it"""
    try:
        ah_poll.Poller(DATA, log.info).new_token(*ah_poll.parse_key(text))
    except RuntimeError as e:
        raise ValueError(str(e)) from None
    ah_poll.write_atomic(p('client_key.txt'), text.encode(), 0o600)
    log.info('Battle.net key saved')


def key():
    where = 'Battle.net %s (the same as on the Windows PC, or from develop.battle.net/access/clients)'
    cid = ask(where % 'client ID', False)
    text = 'client id: %s\nclient secret: %s\n' % (cid, ask(where % 'client secret', True))
    try:
        save_key(text)
    except ValueError as e:
        sys.exit(str(e))
    print('Battle.net accepted the key; the first prices arrive within 5 minutes')


def pair(code=None):
    code = code or secrets.token_hex(5)
    ah_poll.write_atomic(p('pair.json'), json.dumps({'code': code, 'until': int(time.time()) + PAIR_S, 'tries': 0}).encode(), 0o600)
    return code


def setup(code=None):
    if sys.platform != 'darwin':
        sys.exit('setup is for the Mac mini')
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    tok = p('sync_token.txt')
    if not os.path.exists(tok):
        ah_poll.write_atomic(tok, (secrets.token_urlsafe(24) + '\n').encode(), 0o600)
    os.makedirs(os.path.dirname(PLIST), exist_ok=True)
    with open(PLIST, 'wb') as f:
        plistlib.dump({'Label': LABEL, 'ProgramArguments': [sys.executable, os.path.join(HERE, 'fp_mini.py'), 'run'], 'RunAtLoad': True,
                       'KeepAlive': True, 'ThrottleInterval': 30, 'ProcessType': 'Background',
                       'EnvironmentVariables': {'FP_SERVICE': '1', 'FP_DATA': DATA, 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'},
                       'StandardErrorPath': p('mini-crash.log')}, f)
    dom = 'gui/%d' % os.getuid()
    subprocess.run(['launchctl', 'bootout', dom + '/' + LABEL], capture_output=True)
    r = subprocess.run(['launchctl', 'bootstrap', dom, PLIST], capture_output=True, text=True)
    if r.returncode:
        sys.exit('launchctl: ' + r.stderr.strip())
    pm = subprocess.run(['pmset', '-g'], capture_output=True, text=True).stdout
    m = re.search(r'^\s*sleep\s+(\d+)', pm, re.M)
    print('\nRunning, and it starts by itself when you log in to this Mac.')
    if m and m.group(1) != '0':
        print('This Mac goes to sleep after %s minutes, which stops the tracking. Turn that off in System Settings > Energy.' % m.group(1))
    if not os.path.exists(p('client_key.txt')):
        print('Auction tracking starts once the Battle.net key is entered: python3 sync/fp_mini.py key')
    print_pair(pair(code))


def print_pair(code):
    print('\nOne-time code %s, valid for one machine and one hour ("fp_mini.py pair" makes another).' % code)
    print('MacBook, in the ForeverPlan folder:\n  python3 sync/fp_client.py setup --server http://%s:%d --pair %s' % (lan_name(), PORT, code))
    print('Windows PC, in PowerShell in the ForeverPlan folder:\n  powershell -ExecutionPolicy Bypass -File sync\\fp_client.ps1 -Setup -Server http://%s:%d -Pair %s' % (lan_name(), PORT, code))


def status(port=PORT):
    with open(p('sync_token.txt')) as f:
        t = f.read().strip()
    req = urllib.request.Request('http://127.0.0.1:%d/v1/status' % port, headers={'Authorization': 'Bearer ' + t})
    s = json.load(urllib.request.urlopen(req, timeout=30))
    ago = lambda x: '%d min ago' % ((s['now'] - x) // 60) if x else 'never'
    pl = s.get('poll') or {}
    print('auction poll: %s%s' % (ago(pl.get('ok')), '  LAST ERROR: ' + pl['error'] if pl.get('error') else ''))
    print('snapshots: %d   database: %s   market prices: %s' % (s['snapshots'], json.dumps(s.get('database')), ago(s.get('market'))))
    for c, x in s['clients'].items():
        print('%s: last data %s, addon %s' % (c, ago(x['last_push']), x['addon']))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('cmd', choices=('setup', 'key', 'pair', 'run', 'status', 'uninstall'))
    ap.add_argument('--code', help='use this one-time code instead of a random one')
    ap.add_argument('--port', type=int, default=PORT)
    a = ap.parse_args()
    if a.cmd == 'setup':
        setup(a.code)
    elif a.cmd == 'key':
        key()
    elif a.cmd == 'pair':
        print_pair(pair(a.code))
    elif a.cmd == 'run':
        run(a.port)
    elif a.cmd == 'status':
        status(a.port)
    else:
        subprocess.run(['launchctl', 'bootout', 'gui/%d/%s' % (os.getuid(), LABEL)], capture_output=True)
        if os.path.exists(PLIST):
            os.remove(PLIST)
        print('stopped; the data stays in ' + DATA)


if __name__ == '__main__':
    main()
