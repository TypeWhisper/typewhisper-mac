#!/usr/bin/env python3
"""Writes the XcodeGen targets and Info.plists of the insertion keys.

macOS reads the shortcut of a service from the Info.plist of its app, so each key in
AppStore/InsertionKeys/InsertionKeys.json needs an app of its own. They differ only in
their Info.plist. Run by generate_project.sh; the output is not committed.
"""

import json
import plistlib
import shutil
from pathlib import Path

FOLDER = Path(__file__).resolve().parents[2] / "AppStore" / "InsertionKeys"
OUTPUT = FOLDER / "Generated"
MODIFIER_SYMBOLS = {"command": "@", "shift": "$", "option": "~", "control": "^"}


def key_equivalent(key: dict) -> str:
    # macOS takes a function key without modifiers only after a backslash.
    prefix = "".join(MODIFIER_SYMBOLS[name] for name in key["modifiers"]) or "\\"
    return prefix + key["character"]


def info_plist(key: dict) -> dict:
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "$(EXECUTABLE_NAME)",
        "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "$(EXECUTABLE_NAME)",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "$(MARKETING_VERSION)",
        "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
        "LSApplicationCategoryType": "public.app-category.productivity",
        "LSMinimumSystemVersion": "$(MACOSX_DEPLOYMENT_TARGET)",
        "LSUIElement": True,
        "TypeWhisperAppBundleIdentifier": "$(TYPEWHISPER_APPSTORE_BUNDLE_ID)",
        "TypeWhisperAppGroup": "$(APP_GROUP_ID)",
        "TypeWhisperInsertionKey": key["id"],
        "NSServices": [
            {
                # InsertionKey.serviceName in the app.
                "NSMenuItem": {"default": f"Dictate with $(TYPEWHISPER_APPSTORE_PRODUCT_NAME) ({key['id']})"},
                "NSMessage": "dictate",
                "NSPortName": "$(EXECUTABLE_NAME)",
                "NSKeyEquivalent": {"default": key_equivalent(key)},
                "NSReturnTypes": ["public.utf8-plain-text", "NSStringPboardType"],
                "NSTimeout": "120000",
                "NSRequiredContext": {},
            }
        ],
    }


def main() -> None:
    keys = json.loads((FOLDER / "InsertionKeys.json").read_text(encoding="utf-8"))
    shutil.rmtree(OUTPUT, ignore_errors=True)
    OUTPUT.mkdir()
    targets = {}
    dependencies = []
    for key in keys:
        target = f"InsertionKey-{key['id']}"
        plist = OUTPUT / f"{key['id']}.plist"
        plist.write_bytes(plistlib.dumps(info_plist(key)))
        targets[target] = {
            "templates": ["InsertionKey"],
            "templateAttributes": {"key": key["id"], "module": target.replace("-", "_")},
        }
        dependencies.append(
            {
                "target": target,
                "embed": True,
                "link": False,
                "copy": {"destination": "wrapper", "subpath": "Contents/Library/InsertionKeys"},
            }
        )
    targets["TypeWhisperAppStore"] = {"dependencies": dependencies}
    # XcodeGen reads YAML, and JSON is valid YAML.
    (OUTPUT / "targets.yml").write_text(json.dumps({"targets": targets}, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
