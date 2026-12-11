#!/usr/bin/env python3
"""Verify Semantic Search string catalog is verbatim against the pinned cassini-ux catalog."""
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('semantic_search_strings', ROOT / 'scripts/generate-semantic-search-strings.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.check()
source = {e['id']: e for e in json.loads((ROOT / module.SOURCE).read_text())['entries']}
catalog = json.loads((ROOT / module.OUTPUT).read_text())['strings']
for key, entry in catalog.items():
    for language in module.LANGUAGES:
        expected = source[key]['en'] if language == 'en' else source[key]['l10n'][language]['text']
        assert entry['localizations'][language]['stringUnit']['value'] == expected, (key, language)
assert {
    'models.semanticSearch.name',
    'models.semanticSearch.description.short',
    'models.semanticSearch.downloadFailed',
    'models.semanticSearch.downloadTimedOut',
    'models.semanticSearch.downloadOffline',
    'models.semanticSearch.downloadNoSpace',
    'models.semanticSearch.removeFailed',
} <= catalog.keys()
print('Semantic Search: verbatim six-language catalog verified')
