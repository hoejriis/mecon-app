# Translations

The app inherits MeshCore One's translations and supports multiple languages. This guide is adapted from upstream for this repository. You can help improve translations without any coding tools or experience.

## Supported Languages

| Language              | Code    | Status             |
|-----------------------|---------|--------------------|
| Dutch                 | nl      | AI-translated      |
| English               | en      | Complete (source)  |
| French                | fr      | AI-translated      |
| German                | de      | AI-translated      |
| Italian               | it      | Verified by corradoignoti |
| Korean                | ko      | AI-translated      |
| Polish                | pl      | AI-translated      |
| Portuguese (Portugal) | pt      | Verified by zadoke |
| Russian               | ru      | AI-translated      |
| Simplified Chinese    | zh-Hans | Verified by MGJ520 |
| Spanish               | es      | AI-translated      |
| Ukrainian             | uk      | AI-translated      |

Languages marked "AI-translated" were generated using AI and may contain errors. Native speaker verification is welcome.

"Verified" covers the strings inherited from MeshCore One. Text added by this project is in English only, in every other language too: the MECON Backend screens, coverage, reception capture, reporting, the first-launch choices and a few Chats messages.

## Quick Reference

Translation files use a simple format:

```
/* Description of what this text is for */
"settings.title" = "Settings";
```

- **Left side** (`"settings.title"`) — the key. Don't change this.
- **Right side** (`"Settings"`) — the translation. This is what you edit.
- **`%@`** — a placeholder for text (e.g., a name). Keep it in your translation.
- **`%d`** — a placeholder for a number. Keep it in your translation.
- **Comments** (`/* ... */`) — context to help you translate. Don't edit these.

## How to Improve Existing Translations

Changes are made on the forge, [git.deimos.dk/hoejriis/mecon-app](https://git.deimos.dk/hoejriis/mecon-app), where pull requests and CI run. The copy on GitHub is a mirror: nothing is merged there.

- **With a forge account:** open your language's folder under [`MC1/Resources/Localization/`](MC1/Resources/Localization/) (for example `de.lproj` for German), fork the repository on the forge, edit the `.strings` file in your fork, and open a pull request against `main`.
- **Without one:** send the change as an Issue, with the language, the file, the key and your text. [CONTRIBUTING.md](CONTRIBUTING.md) says where.

**Example:** Fixing a German translation in `de.lproj/Settings.strings`:

```
/* Before */
"settings.title" = "Einstellungen";

/* After — your improved translation */
"settings.title" = "Konfiguration";
```

## How to Add Missing Translations

If you see English text while using the app in another language, a translation is missing. Text that this project added (see above) is English only for now.

1. Find the English text in the `.strings` files under `MC1/Resources/Localization/en.lproj/`.
2. Note the **key** (the left side of the `=` sign) and which **file** it's in.
3. Add a line with the key and your translation to the same file in your language's folder (e.g., `de.lproj/`):
   ```
   "the.key.you.found" = "Your translation here";
   ```
4. Send it as described above.

## How to Request a New Language

Open an [issue](https://git.deimos.dk/hoejriis/mecon-app/issues) and include:

- The language name and code (e.g., "Japanese — ja")
- Whether you'd be willing to help review translations

New languages are welcome; native speaker review makes a big difference.

## File Structure

Translation files are organized by feature under `MC1/Resources/Localization/`:

```
Localization/
  en.lproj/           # English (source language)
    Localizable.strings       # Common strings (buttons, tabs, errors)
    Localizable.stringsdict   # Pluralization rules for common strings
    Chats.strings             # Chat feature
    Chats.stringsdict         # Pluralization for chat feature
    Contacts.strings          # Contacts and nodes
    Map.strings               # Map feature
    Map.stringsdict           # Pluralization for map feature
    Onboarding.strings        # Onboarding flow
    Settings.strings          # Settings screens
    Settings.stringsdict      # Pluralization for settings screens
    Tools.strings             # Tools feature
    RemoteNodes.strings       # Remote nodes feature
    RemoteNodes.stringsdict   # Pluralization for remote nodes
    WhatsNew.strings          # What's New screen
  de.lproj/           # German
  nl.lproj/           # Dutch
  ...                 # Other languages
```

---

## For Developers

The sections below are for code contributors adding new strings or working with pluralization. If you're only translating, you can stop here.

### Adding New Strings

#### Step 1: Add to English .strings File

Add your string to the appropriate feature file in `en.lproj/`:

```
/* Location: MyView.swift - Purpose: Button to submit form */
"myFeature.submitButton" = "Submit";
```

Include a comment with file location and purpose.

#### Step 2: Use the Generated Constant

SwiftGen generates type-safe constants. After building, use:

```swift
// For Localizable.strings
L10n.Localizable.Common.ok

// For feature-specific files
L10n.Chats.Conversation.sendButton
L10n.Settings.Account.title
```

#### Step 3: Add Translations

For a string on a screen inherited from MeshCore One, add the same key to all other language files. The screens this project added are English only; add their strings to `en.lproj` alone. You can use AI translation as a starting point, but mark it for review:

```
/* Location: MyView.swift - Purpose: Button to submit form */
/* AI-translated - please verify with native speakers. */
"myFeature.submitButton" = "Absenden";
```

### Language Notes

#### Pluralization

Use `.stringsdict` files for strings that change based on quantity.

##### Simple Languages (English, German, Dutch, Spanish, French, Italian, Portuguese)

These languages use two forms: `one` (exactly 1) and `other` (0, 2+).

```xml
<key>items.count</key>
<dict>
    <key>NSStringLocalizedFormatKey</key>
    <string>%#@count@</string>
    <key>count</key>
    <dict>
        <key>NSStringFormatSpecTypeKey</key>
        <string>NSStringPluralRuleType</string>
        <key>NSStringFormatValueTypeKey</key>
        <string>d</string>
        <key>one</key>
        <string>%d item</string>
        <key>other</key>
        <string>%d items</string>
    </dict>
</dict>
```

##### Single-Category Languages (Korean, Simplified Chinese)

The plural rules for these languages have only one category, so provide only the `other` form.

```xml
<key>other</key>
<string>메시지 %d개</string>
```

##### Slavic Languages (Polish, Russian, Ukrainian)

These languages have complex plural rules with four forms:

| Form  | Polish Example    | Numbers             |
|-------|-------------------|---------------------|
| one   | 1 wiadomosc       | 1                   |
| few   | 2-4 wiadomosci    | 2-4, 22-24, 32-34… |
| many  | 5-21 wiadomosci   | 0, 5-21, 25-31…    |
| other | 1.5 wiadomosci    | Fractions           |

Example for Russian:
```xml
<key>one</key>
<string>%d сообщение</string>
<key>few</key>
<string>%d сообщения</string>
<key>many</key>
<string>%d сообщений</string>
<key>other</key>
<string>%d сообщений</string>
```

#### Korean

- Use Apple's Korean iOS terminology, for example 계속 rather than 계속하기 and 암호 rather than 비밀번호.
- After a `%@` placeholder, write particles in the combined form, such as 을(를), 이(가), and 와(과).

### Testing Translations

1. Build the app
2. Change the simulator/device language in Settings
3. Launch the app and verify strings appear correctly

For German translations, test at the largest Dynamic Type size since German words are often longer than English.

## Questions

Open an issue for translation questions or to report incorrect translations.
