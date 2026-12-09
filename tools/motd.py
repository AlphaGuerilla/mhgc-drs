"""Build the server welcome message (MOTD) carrying CSP extra options.

CSP reads extra options from the end of the welcome message: one or more tabs, then
'$CSP0:' and the options as zlib-compressed UTF-8, base64 without '=' padding.
(Format as documented by CSP's "Server extra options" page and implemented by AssettoServer.)

Usage:
  python3 tools/motd.py --url URL [--welcome TEXT] [--set key=value ...] [--out FILE]
  python3 tools/motd.py --decode FILE      # check a MOTD text: prints the options inside
"""
import argparse
import base64
import re
import sys
import zlib

SEPARATOR = '\t' * 32 + '$CSP0:'


def options_text(url, settings):
    lines = ['[SCRIPT_MHGC_DRS]', f"SCRIPT = '{url}'", 'REQUIRED = 0']
    for key, value in settings:
        lines.append(f'{key} = {value}')
    return '\n'.join(lines) + '\n'


def encode(welcome, options):
    packed = base64.b64encode(zlib.compress(options.encode('utf-8'), 9)).decode('ascii').rstrip('=')
    return f'{welcome}{SEPARATOR}{packed}'


def decode(text):
    m = re.search(r'\t+\$CSP0:(\S+)', text)
    if not m:
        return text, None
    data = m.group(1)
    data += '=' * (-len(data) % 4)
    return text[:m.start()], zlib.decompress(base64.b64decode(data)).decode('utf-8')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--url')
    ap.add_argument('--welcome', default='Welcome to MHGC. DRS rules by MHGC DRS: see the HUD at the top of the screen.')
    ap.add_argument('--set', action='append', default=[], help='extra option, key=value')
    ap.add_argument('--out')
    ap.add_argument('--decode')
    a = ap.parse_args()
    if a.decode:
        welcome, opts = decode(open(a.decode, encoding='utf-8').read())
        print('welcome:', welcome.strip())
        print('options:' if opts else 'no CSP options found')
        print(opts or '')
        return 0 if opts else 1
    if not a.url:
        ap.error('--url is required')
    settings = [tuple(s.split('=', 1)) for s in a.set]
    opts = options_text(a.url, [(k.strip(), v.strip()) for k, v in settings])
    text = encode(a.welcome, opts)
    assert decode(text)[1] == opts
    if a.out:
        open(a.out, 'w', encoding='utf-8', newline='').write(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == '__main__':
    sys.exit(main())
