# AMD Power Gadget Simplified Chinese Language Pack (Localization) Implementation Plan

**Status**: ✅ Completed (completion time: 2026-10-23)
**Created**: 2026-10-23

## Task Goal and Background

The AMD Power Gadget app is currently all-English with no localization infrastructure (0 occurrences of `NSLocalizedString`, only `Base.lproj/Main.storyboard`, and `knownRegions` contains only `en` + `Base`). Goal: add a Simplified Chinese language pack so the app automatically displays Chinese when the system language is Chinese, and falls back to English in other locales.

Translation requirements: use standard computer-domain terminology; keep CPU-domain proper nouns (P-State, SpeedShift, SMC, IPC, CCX, etc.) in English untranslated.

## Current-State Analysis (Findings)

- UI tech stack: Storyboard-driven (AppKit), `NSMainStoryboardFile = Main`; Swift code only does IBOutlet binding and dynamic value assignment.
- String volume to translate: about 60–70 strings in the Storyboard (about half are standard system menu items, localized automatically by the system and skipped); about 50 strings in Swift code (alerts, status bar menu, dynamically formatted text), across about 6–8 files.
- No language-branched logic needs cleanup; the storyboard contains one leftover junk string (`Family: 12 ddd deded...`), which was cleaned up in passing during translation.

## Task Breakdown

- [x] 1. Project configuration: add `zh-Hans` to `knownRegions` in `project.pbxproj`; create the `zh-Hans.lproj` directory — done automatically via the official `xcodebuild -exportLocalizations` / `-importLocalizations` flow, no hand-written pbxproj edits
- [x] 2. Storyboard localization: `zh-Hans.lproj/Main.strings` (110 entries; 55 translated, 55 kept as-is; standard system menu items use target=source and are left to AppKit runtime localization); junk string cleaned up (title emptied; overwritten at runtime by setupOverview)
- [x] 3. Code string localization: `zh-Hans.lproj/Localizable.strings` (45 entries; 40 translated, 5 kept); hardcoded strings in 7 Swift files converted to `NSLocalizedString` (key = English source text; no en.lproj, English falls back to the key); format strings converted to `String(format:)`; also fixed `Ghz→GHz`, `Mhz→MHz`, and `Storage:`'s `%d→%@` (storageGB being a String was a real bug)
- [x] 4. Build verification: `xcodebuild` Release build passes; the `.app` contains `zh-Hans.lproj/{Main,Localizable,InfoPlist}.strings`; language selection verified — zh-Hans shows Chinese, ja/fr fall back to English; `plutil -lint` all OK
- [x] 5. External review: plan review passed (all 3 preconditions satisfied); code review (review_code timed out twice, switched to the chat channel) found the UInt64→`%d`/`%X` 32-bit truncation hazard (pre-existing in the original code); `UInt32()` casts added for the CPUID and SMC chip ID arguments (CPUID is 32-bit by architecture); rebuild passed

## Acceptance Results

- Build passes with no new warnings/errors.
- Under Chinese (zh-Hans), windows, menus, buttons, and alerts display Chinese; English and other languages fall back to English, unchanged from before.
- Placeholder verification script: Main.strings 110/110 and Localizable.strings 45/45 with identical format-specifier sequences.
- Outstanding: not git committed (awaiting user instruction); archiving (docs/Task/Archive/2026-10/) to be handled together with the first commit.

## Lessons Learned

- `xcodebuild -exportLocalizations` + translating the XLIFF + `-importLocalizations` is a safe path with zero hand-written pbxproj edits; the import automatically creates the variant group and attaches it to the Resources phase.
- Standard system menu items (About/Hide/Quit/Services/Window/Edit/Help) must be target=source in the strings file, otherwise they override AppKit's canonical localization.
- In Swift `String(format:)`, pairing `UInt64` directly with `%d`/`%X` does not crash (the ABI passes 64-bit args) but truncates; 32-bit semantic values should be explicitly cast with `UInt32()`.
- The 7px miniature abbreviated menu bar labels (TEM/PWR) should not be translated; translation breaks the layout.

## Key Translation Glossary (Conventions)

| English | Chinese | Notes |
|---|---|---|
| Fan Control | Fan Control | |
| Speed Steps | Speed Steps | performance-state steps in the AMD context |
| SpeedShift | SpeedShift | proper noun kept |
| P-State | P-State | kept |
| Effective Frequency | Effective Frequency | |
| Frequency | Frequency | |
| Temperature | Temperature | |
| Power | Power | power-meter context |
| Demand | Utilization | CPU demand |
| Low Power State | Low Power State | |
| Advanced Options | Advanced Options | |
| Apply / Revert | Apply / Revert | |
| Import / Export | Import / Export | |
| Take Off | Take Off | figurative name for the full-speed fan setting |
| SMC Fans | SMC Fans | SMC kept |
| motherboard | Motherboard | |
| Not yet supported | Not yet supported | |
| Could not found driver... | Could not find driver… | |
| Launch in menu bar at login | Launch in menu bar at login | |
| Show metrics in menu bar | Show metrics in menu bar | |
| Quit and Download | Quit and Download | |
| Close without saving | Close without saving | |

## Expected Outcome and Acceptance Criteria

- Build passes with no new warnings.
- When the system language is Simplified Chinese: windows, menus, buttons, and alerts all display Chinese.
- When the system language is English or any other language: displays English identical to before the change.
- Formatted strings (frequency/temperature/power) output correctly in Chinese with no placeholders lost.

## Risks and Mitigations

- Risk: `Main.strings` drifting out of sync after later storyboard revisions. Mitigation: use the strings-file approach rather than a duplicated storyboard; keys are object IDs, so diffs can be regenerated when Xcode revises the storyboard.
- Risk: format placeholders broken by translation. Mitigation: all format strings keep `%d`/`%.2f` in `Localizable.strings`, manually checked after translation.
- Risk: hand-edited pbxproj errors making the project unopenable. Mitigation: verify with `xcodebuild` immediately after editing.

## Implementation Order and Dependencies

1 → 2 → 3 can be partially parallelized (2 and 3 have no dependency between them); 4 depends on all; 5 runs after 4 passes.
