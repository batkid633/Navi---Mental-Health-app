"""Download only the public, checksum-pinned test sentiment lexicon."""
import hashlib
import os
from pathlib import Path
import urllib.request

destination = Path(os.environ.get('NLTK_DATA', 'verification/.results/nltk_data'))
target = destination / 'sentiment/vader_lexicon.zip'
target.parent.mkdir(parents=True, exist_ok=True)
url = 'https://raw.githubusercontent.com/nltk/nltk_data/gh-pages/packages/sentiment/vader_lexicon.zip'
payload = urllib.request.urlopen(url, timeout=60).read()
if hashlib.sha256(payload).hexdigest() != '8adba4294eef3964d820bf655e37e61bdc3a341994356af59b74fb3b4a36ce5c':
    raise RuntimeError('Sentiment test lexicon checksum mismatch')
target.write_bytes(payload)
print(f'Verified public test lexicon at {target}')
