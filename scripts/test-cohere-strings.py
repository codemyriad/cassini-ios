#!/usr/bin/env python3
"""Verify Cohere Transcribe 2 Nano string catalog is verbatim against the pinned cassini-ux catalog."""
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('cohere_strings', ROOT / 'scripts/generate-cohere-strings.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.check()
source = {e['id']: e for e in json.loads((ROOT / module.SOURCE).read_text())['entries']}
catalog = json.loads((ROOT / module.OUTPUT).read_text())['strings']
for key, entry in catalog.items():
    for language in module.LANGUAGES:
        expected = source[key]['en'] if language == 'en' else source[key]['l10n'][language]['text']
        assert entry['localizations'][language]['stringUnit']['value'] == expected, (key, language)
assert {'models.cohereNano.name', 'models.cohereNano.description.short',
        'models.cohereNano.tradeoffNote', 'models.cohereNano.nowDefault'} <= catalog.keys()
assert {'settings.transcriptStyle' + suffix for suffix in
        ('', '.clean', '.verbatim', '.help', '.upgrade')} <= catalog.keys()
print('Cohere Nano: verbatim six-language catalog verified')
