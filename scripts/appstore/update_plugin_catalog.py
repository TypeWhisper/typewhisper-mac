#!/usr/bin/env python3
"""Writes AppStore/Resources/AppStorePluginCatalog.json.

The Mac App Store edition cannot download plugins. Its marketplace lists the
first-party plugins that are signed into the app bundle instead. This script
takes the plugin targets from appstore-project.yml and copies their store
metadata (descriptions, categories, links) from the public registry feed, so
the marketplace reads the same as in the direct-distribution app.

Usage: scripts/appstore/update_plugin_catalog.py [--feed path-or-url]
"""

import argparse
import json
import pathlib
import re
import sys
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
SPEC = ROOT / "appstore-project.yml"
PLUGINS = ROOT / "TypeWhisperPluginSDK" / "Plugins"
OUTPUT = ROOT / "AppStore" / "Resources" / "AppStorePluginCatalog.json"
DEFAULT_FEED = "https://typewhisper.github.io/typewhisper-mac/plugins-community-v1.json"
METADATA_KEYS = (
    "name", "author", "description", "descriptions", "category", "categories",
    "capabilities", "iconSystemName", "requiresAPIKey", "hosting", "locality",
    "detailsURL", "homepageURL", "iconURL", "iconDarkURL",
)
# Metadata for plugins whose App Store build drops features that the registry
# feed describes.
APP_STORE_OVERRIDES = {
    "com.typewhisper.openai": {
        "name": "OpenAI",
        "description": "Cloud transcription, prompt processing, and text-to-speech with your OpenAI API key.",
        "descriptions": {
            "de": "Cloud-Transkription, Prompt-Verarbeitung und Text-to-Speech mit deinem OpenAI-API-Key.",
            "ja": "OpenAI APIキーで、クラウド文字起こし、プロンプト処理、音声合成を利用できます。",
            "ru": "Облачное распознавание речи, обработка текста и синтез речи с ключом API OpenAI.",
        },
        "requiresAPIKey": True,
    },
    "com.typewhisper.cohere-transcribe": {
        "description": "Local speech-to-text powered by Cohere Transcribe 2 on Apple Silicon. 14 languages, detects the language and returns word timestamps. No API key required.",
        "descriptions": {
            "de": "Lokale Spracherkennung mit Cohere Transcribe 2 auf Apple Silicon. 14 Sprachen, erkennt die Sprache und liefert Wortzeitstempel. Kein API-Key nötig.",
            "es": "Voz a texto local con Cohere Transcribe 2 en Apple Silicon. 14 idiomas, detecta el idioma y devuelve marcas de tiempo por palabra. No necesita clave de API.",
            "ja": "Apple Silicon上で動作するCohere Transcribe 2によるローカル音声認識です。14言語に対応し、言語を検出して単語ごとのタイムスタンプを返します。APIキーは不要です。",
            "zh-Hans": "基于 Cohere Transcribe 2 的本地语音转文字，在 Apple 芯片上运行。支持 14 种语言，可检测语言并提供单词级时间戳。无需 API 密钥。",
            "ru": "Локальное распознавание речи с Cohere Transcribe 2 на Mac с чипом Apple. Поддерживает 14 языков, определяет язык и возвращает временные метки слов. Ключ API не требуется.",
        },
    },
    "com.typewhisper.mcp-client": {
        "description": "Connect TypeWhisper workflows to remote MCP tools over Streamable HTTP.",
        "descriptions": {
            "de": "TypeWhisper-Workflows über Streamable HTTP mit entfernten MCP-Tools verbinden.",
            "ja": "TypeWhisperのワークフローをStreamable HTTP経由でリモートのMCPツールに接続します。",
            "zh-Hans": "通过 Streamable HTTP 将 TypeWhisper 工作流连接到远程 MCP 工具。",
            "ru": "Подключайте сценарии TypeWhisper к удалённым инструментам MCP через Streamable HTTP.",
        },
    },
}


def bundled_plugin_targets():
    targets = []
    current = None
    for line in SPEC.read_text().splitlines():
        match = re.match(r"^  (\w+):\s*$", line)
        if match:
            current = match.group(1)
            continue
        if current and re.match(r"^    templates: \[AppStorePlugin\]\s*$", line):
            targets.append(current)
    return targets


def load_feed(location):
    if re.match(r"^https?://", location):
        with urllib.request.urlopen(location, timeout=30) as response:
            return json.load(response)
    return json.loads(pathlib.Path(location).read_text())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--feed", default=DEFAULT_FEED)
    args = parser.parse_args()

    feed = {entry["id"]: entry for entry in load_feed(args.feed)["plugins"]}
    catalog = []
    for target in bundled_plugin_targets():
        manifest = json.loads((PLUGINS / target / "manifest.json").read_text())
        entry = {"id": manifest["id"], "bundleName": f"{target}.bundle"}
        source = feed.get(manifest["id"], {})
        for key in METADATA_KEYS:
            value = source.get(key, manifest.get(key))
            if value is not None:
                entry[key] = value
        entry.update(APP_STORE_OVERRIDES.get(manifest["id"], {}))
        entry.setdefault("name", manifest["name"])
        entry.setdefault("author", manifest.get("author") or "TypeWhisper")
        entry.setdefault("description", manifest["name"])
        # A local translation applies to the matching manifest description. A
        # newer registry description or an App Store override may describe other features.
        russian_description = manifest.get("descriptions", {}).get("ru")
        if russian_description and entry["description"] == manifest.get("description"):
            entry.setdefault("descriptions", {}).setdefault("ru", russian_description)
        if manifest["id"] not in feed:
            print(f"warning: {manifest['id']} is not in the registry feed", file=sys.stderr)
        catalog.append(entry)

    catalog.sort(key=lambda item: item["id"])
    OUTPUT.write_text(json.dumps({"schemaVersion": 1, "plugins": catalog}, indent=2, ensure_ascii=False) + "\n")
    print(f"Wrote {len(catalog)} plugins to {OUTPUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
