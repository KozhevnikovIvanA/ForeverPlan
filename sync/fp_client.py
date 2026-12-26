#!/usr/bin/env python3
"""ForeverPlan sync helper for the MacBook (standard library only). The Windows version is fp_client.ps1.

  python3 sync/fp_client.py setup --server http://MINI.local:8765 --pair CODE [--adopt] [--wait SECONDS]
  python3 sync/fp_client.py once | run | status | uninstall
  python3 sync/fp_client.py key        asks for the Battle.net key in two windows, for this Mac's gear lookup and the Mac mini

After every /reload or logout it sends ForeverPlan's saved data to the Mac mini, and it keeps SyncData.lua (what the
other machine recorded) and Market.lua fresh in the addon folder; the game reads them at the next /reload or login.
Names the Gather panel asks about are looked up from here, straight from Battle.net, and written to GatherGear.lua.
Addon code is replaced only while WoW is closed, and never over a file that was changed by hand on this machine.
"""
import argparse, datetime, gzip, hashlib, ipaddress, json, os, plistlib, re, shutil, socket, subprocess, sys, threading, time, urllib.error, urllib.parse, urllib.request

import ah_poll, gear

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser(os.environ.get('FP_CLIENT_HOME', '~/Library/Application Support/ForeverPlanSync'))
CONF, STATE, LOG = (os.path.join(HOME, n) for n in ('client.json', 'state.json', 'client.log'))
LABEL = 'local.foreverplan.client'
PLIST = os.path.expanduser('~/Library/LaunchAgents/%s.plist' % LABEL)
GAME = '/Applications/World of Warcraft/_forever_'
EVERY, PULL_EVERY, RETRY, GEAR_EVERY = 1, 60, 40, 0.2        # seconds


def log(msg):
    line = time.strftime('%Y-%m-%d %H:%M:%S ') + msg
    print(line, flush=True)
    if os.path.exists(LOG) and os.path.getsize(LOG) > 1 << 20:
        os.replace(LOG, LOG + '.1')
    with open(LOG, 'a') as f:
        f.write(line + '\n')


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return {}


def save(path, data, mode=0o600):
    write(path, json.dumps(data, indent=1).encode(), mode)


def write(path, data, mode=0o644):
    tmp = path + '.fptmp'
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode), 'wb') as f:
        f.write(data)
    os.replace(tmp, path)


def file_sha(path):
    try:
        with open(path, 'rb') as f:
            return hashlib.sha256(f.read()).hexdigest()
    except FileNotFoundError:
        return None


def wow_running():
    # the game's own process; the launcher and helpers have other names
    return subprocess.run(['pgrep', '-f', r'_forever_/.*\.app/Contents/MacOS/'], capture_output=True).returncode == 0


class Client:
    def __init__(self):
        self.c, self.s = load(CONF), load(STATE)
        if not self.c.get('server'):
            sys.exit('not set up yet: run setup first')
        self.addon = os.path.join(self.c['game'], 'Interface', 'AddOns', 'ForeverPlan')
        self.gear_stamp = None
        self.gear = gear.Gear(HOME, ah_poll.Poller(HOME, log), log)

    def call(self, path, body=None, **q):
        url = '%s%s?%s' % (self.c['server'].rstrip('/'), path, urllib.parse.urlencode(dict(q, client=self.c['name'])))
        req = urllib.request.Request(url, data=body, headers={'Authorization': 'Bearer ' + self.c['token'], 'Content-Type': 'application/octet-stream'})
        with urllib.request.urlopen(req, timeout=60) as r:
            data = r.read()
            want = r.headers.get('X-Sha256')
        if want and hashlib.sha256(data).hexdigest() != want:
            raise OSError('download was cut off')
        return data

    def saved_file(self):
        acc = os.path.join(self.c['game'], 'WTF', 'Account')
        fs = [os.path.join(acc, a, 'SavedVariables', 'ForeverPlan.lua') for a in (os.listdir(acc) if os.path.isdir(acc) else [])]
        fs = [f for f in fs if os.path.exists(f)]
        return max(fs, key=os.path.getmtime) if fs else None

    def push(self):
        f = self.saved_file()
        if not f:
            return
        st = os.stat(f)
        stamp = [st.st_mtime_ns, st.st_size]
        if self.s.get('pushed') == stamp or time.time() - st.st_mtime < 3:       # the game may still be writing it
            return
        with open(f, 'rb') as h:
            text = h.read()
        if [os.stat(f).st_mtime_ns, len(text)] != stamp:
            return
        tz = int(datetime.datetime.now().astimezone().utcoffset().total_seconds())
        r = json.loads(self.call('/v1/push', gzip.compress(text, 6), tz=tz))
        self.s['pushed'] = stamp
        save(STATE, self.s)
        log('sent saved data (%d KB), %s new records' % (len(text) // 1024, r.get('added')))

    def look_up(self):
        """look up the gear of the names in the newest saved data (Gather panel, "Get gear")"""
        f = self.saved_file()
        if not f:
            return
        st = os.stat(f)
        stamp = [st.st_mtime_ns, st.st_size]
        if self.gear_stamp == stamp or time.time() - st.st_mtime < 0.3:
            return
        with open(f, encoding='utf-8', errors='replace') as h:
            text = h.read()
        if not text.rstrip().endswith(('}', 'nil')):                       # still being written
            return
        self.gear_stamp = stamp                                   # whatever happens now, the next /reload asks again
        m = re.search(r'\["gearReq"\]\s*=\s*"((?:[^"\\]|\\.)*)"', text)
        if not (m and m[1]):
            return
        if not os.path.exists(os.path.join(HOME, 'client_key.txt')):
            return log('gear lookup: no Battle.net key on this Mac yet')
        # new names first, so that they are ready for the next /reload; then renew what was looked up a while ago
        for ttl in (gear.OK_TTL, gear.FRESH):
            lua, n = self.gear.lookup(m[1].split(';'), ttl)
            if n or ttl == gear.OK_TTL:
                write(os.path.join(self.addon, 'GatherGear.lua'), lua.encode())

    def pull(self, adopt=False):
        man = json.loads(self.call('/v1/manifest'))
        for name, want in man['data'].items():
            f = os.path.join(self.addon, name)
            if file_sha(f) != want:
                write(f, self.call('/v1/file', name=name))
                log('updated ' + name)
        gear = os.path.join(self.addon, 'GatherGear.lua')         # the .toc lists it, so the game wants it to exist
        if not os.path.exists(gear):
            write(gear, b'-- No gear lookups on this machine yet.\n')
        todo = {n: h for n, h in man['addon'].items() if file_sha(os.path.join(self.addon, n)) != h}
        mine = self.s.setdefault('addon', {})
        if adopt:                                                 # also when the update has to wait for WoW to close
            for n in todo:
                mine[n] = file_sha(os.path.join(self.addon, n))
        for n, h in man['addon'].items():
            if n not in todo and mine.get(n) != h:
                mine[n] = h                                       # already current
        held = sorted(n for n in todo if os.path.exists(os.path.join(self.addon, n)) and mine.get(n) != file_sha(os.path.join(self.addon, n)))
        if held != self.s.get('held', []):
            self.s['held'] = held
            if held:
                log('changed by hand on this machine, so the addon is not updated: ' + ', '.join(held))
        if todo and not held:                                     # all files or none: they belong together
            if wow_running():
                if not self.s.get('waiting'):
                    log('addon update waits until WoW is closed')
                self.s['waiting'] = True
            else:
                files = {n: self.call('/v1/file', name=n) for n in todo}
                for n in sorted(files, key=lambda n: n.endswith('.toc')):
                    write(os.path.join(self.addon, n), files[n])
                    mine[n] = todo[n]
                self.s['waiting'] = False
                log('addon updated: ' + ', '.join(sorted(files)))
        save(STATE, self.s)

    def once(self, adopt=False):
        self.push()
        self.pull(adopt)

    def gear_loop(self):                                          # on its own, so that a long upload doesn't hold it up
        while True:
            try:
                self.look_up()
            except Exception as e:                                # one bad answer must not end the lookups
                log('gear lookup: %s' % e)
            time.sleep(GEAR_EVERY)

    def run(self):
        threading.Thread(target=self.gear_loop, daemon=True).start()
        err, pulled = None, 0
        while True:
            try:
                self.push()
                if time.time() - pulled > PULL_EVERY:
                    self.pull()
                    pulled = time.time()
                if err:
                    log('connected again')
                err = None
            except (OSError, ValueError) as e:                    # mini off or not on this network: try again later
                if str(e) != err:
                    err = str(e)
                    log('cannot sync now: ' + err)
                time.sleep(RETRY)
            time.sleep(EVERY)


def reason(e):
    try:
        return json.load(e)['error']
    except (OSError, ValueError, KeyError):
        return 'HTTP %d' % e.code


def ask(text, hidden):
    """one value, in a window on this Mac (never printed)"""
    script = ('set r to display dialog "%s" default answer "" with title "ForeverPlan"%s giving up after 1800\n'
              'if gave up of r then error "timeout"\nreturn text returned of r' % (text, ' with hidden answer' if hidden else ''))
    while True:
        r = subprocess.run(['osascript', '-e', script], capture_output=True, text=True)
        if r.returncode:
            sys.exit('the window was cancelled or timed out')
        if re.fullmatch(r'[A-Za-z0-9]{16,}', r.stdout.strip()):
            return r.stdout.strip()                               # anything else, such as an Enter meant for the game: ask again


def key(c):
    ip = ipaddress.ip_address(socket.gethostbyname(urllib.parse.urlparse(c.c['server']).hostname))
    if not ip.is_loopback and ip not in ipaddress.ip_network('100.64.0.0/10'):
        sys.exit('The Mac mini is not reached through Tailscale here, so the key would travel unencrypted. Use "fp_mini.py key" on the Mac mini.')
    where = 'Battle.net %s, from develop.battle.net/access/clients. Kept on this Mac and the Mac mini only.'
    text = 'client id: %s\nclient secret: %s\n' % (ask(where % 'client ID', False), ask(where % 'client secret', True))
    try:
        ah_poll.Poller(HOME, log).new_token(*ah_poll.parse_key(text))
    except (RuntimeError, ValueError, OSError) as e:
        sys.exit(str(e))
    write(os.path.join(HOME, 'client_key.txt'), text.encode(), 0o600)
    print('Battle.net accepted the key; gear lookups work from now on')
    try:
        c.call('/v1/key', text.encode())
        print('sent to the Mac mini too')
    except urllib.error.HTTPError as e:
        sys.exit('the Mac mini did not take it: ' + reason(e))


def get_token(server, code, wait):
    """exchange the one-time code for the sync token; the mini may not be running yet"""
    end = time.time() + wait
    while True:
        try:
            with urllib.request.urlopen(urllib.request.Request(server.rstrip('/') + '/v1/pair', data=code.encode()), timeout=20) as r:
                return json.load(r)['token']
        except urllib.error.HTTPError as e:
            err = 'the Mac mini refused the code (HTTP %d): wrong, used or expired' % e.code
        except (OSError, ValueError) as e:
            err = 'cannot reach %s: %s' % (server, e)
        if time.time() > end:
            sys.exit(err)
        time.sleep(15)


def setup(a):
    game = os.path.abspath(os.path.expanduser(a.game))
    addon = os.path.join(game, 'Interface', 'AddOns', 'ForeverPlan')
    if not os.path.isdir(os.path.join(game, 'Interface')):
        sys.exit('WoW Forever not found in ' + game)
    os.makedirs(HOME, mode=0o700, exist_ok=True)
    save(CONF, {'server': a.server, 'token': get_token(a.server, a.pair, a.wait), 'name': a.name, 'game': game})
    c = Client()
    c.call('/v1/manifest')                                        # stops here if the address or token is wrong
    if os.path.isdir(addon):
        b = os.path.join(game, 'ForeverPlan-backup-' + time.strftime('%Y%m%d-%H%M%S'))
        shutil.copytree(addon, b)
        print('current addon copied to ' + b)
    os.makedirs(addon, exist_ok=True)
    c.once(adopt=a.adopt)
    # launchd runs a copy, so moving or updating the checkout can't break it
    prog = os.path.join(HOME, 'fp_client.py')
    if os.path.abspath(__file__) != prog:
        for n in ('fp_client.py', 'gear.py', 'ah_poll.py'):
            shutil.copyfile(os.path.join(HERE, n), os.path.join(HOME, n))
    os.makedirs(os.path.dirname(PLIST), exist_ok=True)
    with open(PLIST, 'wb') as f:
        plistlib.dump({'Label': LABEL, 'ProgramArguments': [sys.executable, prog, 'run'], 'RunAtLoad': True, 'KeepAlive': True,
                       'ThrottleInterval': 30, 'ProcessType': 'Background', 'StandardErrorPath': os.path.join(HOME, 'crash.log')}, f)
    dom = 'gui/%d' % os.getuid()
    subprocess.run(['launchctl', 'bootout', dom + '/' + LABEL], capture_output=True)
    r = subprocess.run(['launchctl', 'bootstrap', dom, PLIST], capture_output=True, text=True)
    if r.returncode:
        sys.exit('launchctl: ' + r.stderr.strip())
    print('Sync is running. If macOS asks to let Python find devices on your local network, allow it.')
    if c.s.get('held'):
        print('These addon files differ from GitHub and were kept: %s\nRun setup again with --adopt to replace them (a backup is made first).' % ', '.join(c.s['held']))
    if c.s.get('waiting'):
        print('The addon itself is updated once WoW is closed.')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('cmd', choices=('setup', 'key', 'once', 'run', 'status', 'uninstall'))
    ap.add_argument('--server')
    ap.add_argument('--pair', help='the one-time code from the Mac mini')
    ap.add_argument('--wait', type=int, default=0, help='keep trying for this many seconds')
    ap.add_argument('--name', default='mac')
    ap.add_argument('--game', default=GAME)
    ap.add_argument('--adopt', action='store_true', help="replace addon files that differ from GitHub's")
    a = ap.parse_args()
    if a.cmd == 'setup':
        if not (a.server and a.pair):
            ap.error('setup needs --server and --pair (printed by the Mac mini setup)')
        setup(a)
    elif a.cmd == 'uninstall':
        subprocess.run(['launchctl', 'bootout', 'gui/%d/%s' % (os.getuid(), LABEL)], capture_output=True)
        if os.path.exists(PLIST):
            os.remove(PLIST)
        print('sync stopped')
    elif a.cmd == 'status':
        c = Client()
        print(json.dumps(json.loads(c.call('/v1/status')), indent=1))
        print('kept local files:', c.s.get('held') or 'none', '  update waiting for WoW to close:', bool(c.s.get('waiting')))
    elif a.cmd == 'key':
        key(Client())
    elif a.cmd == 'once':
        Client().once(a.adopt)
    else:
        Client().run()


if __name__ == '__main__':
    main()
