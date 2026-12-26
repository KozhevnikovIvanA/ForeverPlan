"""Auction-house poller for macOS/Linux: the Python version of api/fp_poll.ps1 (standard library only).

Downloads our Alliance house and the paired neutral house from the Battle.net API, only when Blizzard has published
a new snapshot, into raw/<day>/<key>_<stamp>.json.gz: the same names and layout as the Windows poller.
The client secret is never printed or logged.
"""
import base64, datetime, email.utils, gzip, json, os, re, shutil, time, urllib.error, urllib.request

REGION, RULESET, HOUSE, NEUTRAL = 'eu', 2, 111, 117
TOKEN_URL = 'https://oauth.battle.net/token'
KEEP_DAYS = 60
RAW_NAME = re.compile(r'^(?:neutral_)?(?:items|commodities)_(\d{8})-\d{6}\.json\.gz$')


def write_atomic(path, data, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = '%s.%d.tmp' % (path, os.getpid())
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode), 'wb') as f:
        f.write(data)
    os.replace(tmp, path)


def read_json(path, default=None):
    try:
        with open(path, encoding='utf-8-sig') as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return default


def parse_key(text):
    """(client id, secret) from the key file: labelled lines, or just the two values"""
    a = re.search(r'(?i)(?:client[\s_\-]*)?id\W+([A-Za-z0-9]{16,})', text)
    b = re.search(r'(?i)secret\W+([A-Za-z0-9]{16,})', text)
    if a and b:
        return a.group(1), b.group(1)
    two = re.findall(r'[A-Za-z0-9]{24,}', text)
    if len(two) >= 2:
        return two[0], two[1]
    raise ValueError('the key file needs a client ID and a client secret')


class Poller:
    def __init__(self, data_dir, log, api=None, token_url=TOKEN_URL):
        self.dir, self.log = data_dir, log
        self.raw = os.path.join(data_dir, 'raw')
        cfg = read_json(os.path.join(data_dir, 'config.json'), {})
        self.region = cfg.get('region', REGION)
        self.ruleset, self.house, self.neutral = cfg.get('ruleset', RULESET), cfg.get('house', HOUSE), cfg.get('neutral', NEUTRAL)
        self.api = api or 'https://%s.api.blizzard.com' % self.region
        self.token_url = token_url
        self.state_file = os.path.join(data_dir, 'poll_state.json')
        self.token_file = os.path.join(data_dir, 'token.json')

    def token(self, force=False):
        t = read_json(self.token_file, {})
        if not force and t.get('expires', 0) > time.time() + 300:
            return t['access_token']
        with open(os.path.join(self.dir, 'client_key.txt'), encoding='utf-8-sig') as f:
            return self.new_token(*parse_key(f.read()))

    def new_token(self, cid, secret):
        req = urllib.request.Request(self.token_url, data=b'grant_type=client_credentials', headers={
            'Authorization': 'Basic ' + base64.b64encode(('%s:%s' % (cid, secret)).encode()).decode()})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                j = json.load(r)
        except urllib.error.HTTPError as e:
            raise RuntimeError('Battle.net refused the client key (HTTP %d)' % e.code) from None
        write_atomic(self.token_file, json.dumps({'access_token': j['access_token'],
                                                  'expires': int(time.time()) + int(j['expires_in'])}).encode(), 0o600)
        return j['access_token']

    def get(self, path, since=None):
        """(status, body, Last-Modified)"""
        url = '%s%s?namespace=dynamic-forever-%s&locale=en_GB' % (self.api, path, self.region)
        for attempt in (1, 2):
            h = {'Authorization': 'Bearer ' + self.token(force=attempt == 2), 'Accept-Encoding': 'gzip'}
            if since:
                h['If-Modified-Since'] = since
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=h), timeout=120) as r:
                    body = r.read()
                    if r.headers.get('Content-Encoding') == 'gzip':
                        body = gzip.decompress(body)
                    return r.status, body, r.headers.get('Last-Modified')
            except urllib.error.HTTPError as e:
                if e.code == 401 and attempt == 1:
                    continue
                return e.code, None, None

    def poll(self):
        """download what is new; returns the new files"""
        state, new, errors = read_json(self.state_file, {}), [], []
        base = '/data/wow/ruleset/%s/auctions/' % self.ruleset
        targets = [('items', base + str(self.house)), ('commodities', base + '%s/commodities' % self.house)]
        if self.neutral:
            targets += [('neutral_items', base + str(self.neutral)), ('neutral_commodities', base + '%s/commodities' % self.neutral)]
        for key, path in targets:
            try:
                status, body, lm = self.get(path, state.get(key))
                if status == 304 or (status == 200 and lm and lm == state.get(key)):
                    continue
                if status != 200:
                    errors.append('%s: HTTP %s' % (key, status))
                    continue
                json.loads(body)                      # never store a cut-off download
            except (OSError, ValueError) as e:
                errors.append('%s: %s' % (key, e))
                continue
            when = email.utils.parsedate_to_datetime(lm) if lm else datetime.datetime.now(datetime.timezone.utc)
            stamp = when.astimezone(datetime.timezone.utc).strftime('%Y%m%d-%H%M%S')
            f = os.path.join(self.raw, stamp[:8], '%s_%s.json.gz' % (key, stamp))
            if not os.path.exists(f):
                write_atomic(f, gzip.compress(body, 6))
                new.append(f)
                self.log('new %s snapshot, published %s UTC, %.1f MB' % (key, stamp, len(body) / 1e6))
            state[key] = lm
            write_atomic(self.state_file, json.dumps(state).encode())
        self.prune()
        if errors:
            raise RuntimeError('; '.join(errors))
        return new

    def prune(self):
        cut = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=KEEP_DAYS)).strftime('%Y%m%d')
        for d in os.listdir(self.raw) if os.path.isdir(self.raw) else []:
            if re.fullmatch(r'\d{8}', d) and d < cut:
                shutil.rmtree(os.path.join(self.raw, d))
                self.log('removed raw snapshots of %s (older than %d days)' % (d, KEEP_DAYS))
