#!/usr/bin/env python3
"""Validate committed Apple catalogs and explicit UI-key coverage without a Mac runtime."""
import argparse
import collections
import json
import pathlib
import plistlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
CATALOGS = ROOT / 'Sources/Fluid/Localization'
# No whitespace flag: ordinary UI copy such as '15% faster' is not a printf template.
FORMAT = re.compile(r'%(?:(\d+)\$)?[-+#0]*(?:\d+)?(?:\.\d+)?(ll|l|h|z)?([diuoxXfFeEgGaAcCsSp@%])')
SUBSTITUTION_NAME = re.compile(r'[^%@\s]+')
FORMAT_SPECIFIER = re.compile(r'(?:ll|l|h|z)?[diuoxX]|l?[fFeEgGaAcs]|[CSp@]')
# Match complete named references first. Otherwise %#@count@ looks like an
# ordinary %@ argument and hides the actual numeric quantity contract.
FORMAT_TOKEN = re.compile(r'%(?:(?P<position>\d+)\$)?#@(?P<name>[^%@\s]+)@|(?P<ordinary>' + FORMAT.pattern + ')')
NAMED_PREFIX = re.compile(r'%(?:\d+\$)?#@')
LANGUAGE = re.compile(r'^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$')
EXPLICIT = re.compile(r'\b(?:AppLocalization\.(?:text|format)|AppBrand\.(?:text|format)|Text|Button|Label|Toggle|Picker|Menu|TextField|SecureField|GroupBox|Section|ProgressView|Link|(?<=\.)(?:help|accessibilityLabel|accessibilityHint|accessibilityValue))\(\s*("(?:[^"\\]|\\.)*")')
NATIVE_COPY = re.compile(r'\b(?:(?:messageText|informativeText)\s*=\s*|addButton\(\s*withTitle:\s*|(?:NSMenuItem|FloatingPromptAction|presentFloatingPrompt)\(\s*title:\s*)("(?:[^"\\]|\\.)*")')

# These named arguments are declared trusted onboarding UI copy. Restrict the audit
# to these presentation sources; generic title/model/user-data fields elsewhere are not UI keys.
ONBOARDING_NAMED_COPY = re.compile(r'\b(?:skipTitle|continueTitle|title)\s*:\s*("(?:[^"\\]|\\.)*")')

# These settings presentation files declare row labels and descriptions as trusted UI copy.
# Do not apply this to stored model/provider/prompt descriptors, whose fields are user data.
SETTINGS_NAMED_COPY = re.compile(r'\b(?:title|description|footnote)\s*:\s*("(?:[^"\\]|\\.)*")')

# The parent's shared rows, groups, banners, chips and menus translate the words they are given, so a literal there
# is a UI key in any file. Log lines and errors of services also use `message:`, so only the banner's one counts.
SHARED_CONTROL = re.compile(r'\b(?:FluidSettings(?:Row|Group)|FluidGroupHeader|FluidNavigationRow|FluidNoticeBanner|FluidFactRow|FluidMenuItem|FluidListHeader|FluidChip|FluidStatusLabel|MeetingCalendarCard|ModelsCard(?:Info)?)\(')
SHARED_CONTROL_COPY = re.compile(r'\b(?:title|description|footnote|hint|detail|error|status|text|placeholder|accessibilityLabel|searchAccessibilityLabel)\s*:\s*("(?:[^"\\]|\\.)*")')
BANNER_COPY = re.compile(r'\bFluidNoticeBanner\([^{]*?\bmessage\s*:\s*("(?:[^"\\]|\\.)*")')
# A list header builds its search prompt from the names of its items.
LIST_ITEM_NAMES = re.compile(r'\bitemName:\s*"([^"\\]+)",\s*itemsName:\s*"([^"\\]+)"')


def settings_copy_source(path):
    return path.name in {'SettingsView.swift', 'AISettingsView+AdvancedSettings.swift'}


def onboarding_copy_source(path):
    return path.name in {
        'WelcomeView.swift', 'OnboardingTryoutStepView.swift', 'OnboardingAIEnhancementStepView.swift',
        'OnboardingCleanupExampleCarousel.swift', 'OnboardingComponents.swift',
    }


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'Duplicate JSON key: {key!r}')
        result[key] = value
    return result


def signature(value, substitutions=None, initial_argument=1):
    arguments = {}
    next_argument = initial_argument
    for token in FORMAT_TOKEN.finditer(value):
        name = token.group('name')
        if name is not None:
            if substitutions is None or name not in substitutions:
                raise ValueError(f'Missing named substitution declaration: {name!r}')
            declaration = substitutions[name]
            index = declaration['argNum']
            position = token.group('position')
            if position and int(position) != index:
                raise ValueError(f'Named substitution {name!r} changes its argument position')
            kind = declaration['formatSpecifier']
            if not position:
                next_argument += 1
        else:
            ordinary = token.group('ordinary')
            if NAMED_PREFIX.match(ordinary):
                raise ValueError(f'Malformed named substitution reference in {value!r}')
            position, length, conversion = FORMAT.fullmatch(ordinary).groups()
            if conversion == '%':
                continue
            index = int(position) if position else next_argument
            if not position:
                next_argument += 1
            kind = (length or '') + conversion
        # Preserve C integer length and argument position; translated reordering must be positional.
        if index in arguments and arguments[index] != kind:
            raise ValueError(f'Conflicting format types in {value!r}')
        arguments[index] = kind
    return arguments


def leaves(node, language):
    if 'stringUnit' in node:
        unit = node['stringUnit']
        if not isinstance(unit.get('value'), str):
            raise ValueError('String unit has no string value')
        yield unit
    for axis, variants in node.get('variations', {}).items():
        if not isinstance(variants, dict) or not variants:
            raise ValueError(f'Empty {axis} variation')
        if axis == 'plural':
            required = {'other'}
            if language == 'ru':
                required |= {'one', 'few', 'many'}
            if not required.issubset(variants):
                raise ValueError(f'{language} plural is missing {required - variants.keys()}')
        for variant in variants.values():
            yield from leaves(variant, language)


def has_plural(node):
    variations = node.get('variations', {})
    return ('plural' in variations
            or any(has_plural(variant) for variants in variations.values() for variant in variants.values())
            or any(has_plural(substitution) for substitution in node.get('substitutions', {}).values()))


def node_contract(node, language, quantity=None):
    """Validate each formatting scope, including quantities not printed in its leaves."""
    substitutions = node.get('substitutions', {})
    if not isinstance(substitutions, dict):
        raise ValueError('Named substitutions must be an object')
    children = []
    for name, declaration in substitutions.items():
        if not isinstance(name, str) or not SUBSTITUTION_NAME.fullmatch(name) or not isinstance(declaration, dict):
            raise ValueError(f'Invalid named substitution declaration: {name!r}')
        position = declaration.get('argNum')
        specifier = declaration.get('formatSpecifier')
        if type(position) is not int or position < 1:
            raise ValueError(f'Named substitution {name!r} has no positive integer argNum')
        if not isinstance(specifier, str) or not FORMAT_SPECIFIER.fullmatch(specifier):
            raise ValueError(f'Named substitution {name!r} has an invalid formatSpecifier')
        child = node_contract(declaration, language, quantity=(position, specifier))
        if has_plural(declaration) and specifier[-1] not in 'diuoxXfFeEgGaA':
            raise ValueError(f'Plural substitution {name!r} requires a numeric formatSpecifier')
        children.append((position, specifier, child))

    units = list(leaves(node, language))
    if not units:
        raise ValueError(f'Empty localization formatting scope for {language}')
    expected = None
    referenced = set()
    for unit in units:
        if language in {'en', 'ru'} and unit.get('state') != 'translated':
            raise ValueError(f'String unit is not translated in {language}')
        # Plural leaves may omit the quantity or refer to other global call
        # arguments. Their implicit formatting starts at the quantity position.
        arguments = signature(unit['value'], substitutions, initial_argument=quantity[0] if quantity else 1)
        if quantity and quantity[0] in arguments and arguments[quantity[0]] != quantity[1]:
            raise ValueError(f'Plural quantity changes format arguments in {language}: {unit["value"]!r}')
        actual = tuple(sorted(arguments.items()))
        if expected is None:
            expected = actual
        elif actual != expected:
            raise ValueError(f'Variation changes format arguments in {language}: {unit["value"]!r}')
        referenced.update(token.group('name') for token in FORMAT_TOKEN.finditer(unit['value']) if token.group('name'))
    if referenced != substitutions.keys():
        raise ValueError(f'Unreferenced named substitution declarations: {sorted(substitutions.keys() - referenced)}')
    # Keep scope signatures separate for translation comparisons, while every
    # use of a global call argument must agree throughout the substitution tree.
    combined = dict(expected)
    for _, _, child in children:
        for position, kind in child[2]:
            if position in combined and combined[position] != kind:
                raise ValueError(f'Nested substitution changes format arguments at position {position} in {language}')
            combined[position] = kind
    # Names are local resource identifiers. Argument positions and types remain
    # the contract even when a translator reorders or renames a substitution.
    return expected, tuple(sorted(children)), tuple(sorted(combined.items()))


def validate_catalog(path):
    data = json.loads(path.read_text(), object_pairs_hook=unique_object)
    if data.get('version') != '1.0' or data.get('sourceLanguage') != 'en':
        raise ValueError('Expected English-source Apple String Catalog version 1.0')
    strings = data.get('strings')
    if not isinstance(strings, dict):
        raise ValueError('Catalog has no strings object')
    plurals = 0
    for key, entry in strings.items():
        if not key or entry.get('shouldTranslate') is False:
            continue
        localizations = entry.get('localizations', {})
        if not {'en', 'ru'}.issubset(localizations):
            raise ValueError(f'{key!r} is missing English or Russian')
        expected = node_contract(localizations['en'], 'en')
        for language, node in localizations.items():
            if not LANGUAGE.fullmatch(language):
                raise ValueError(f'Invalid BCP 47 catalog language {language!r}')
            if node_contract(node, language) != expected:
                raise ValueError(f'{key!r} changes format arguments in {language}')
        if has_plural(localizations['ru']):
            plurals += 1
    return strings, plurals


def missing_literal_keys(strings, source_root=None):
    missing = collections.defaultdict(list)
    source_root = source_root or ROOT / 'Sources/Fluid'
    for path in sorted(source_root.rglob('*.swift')):
        source = path.read_text()
        patterns = [EXPLICIT, NATIVE_COPY]
        if onboarding_copy_source(path):
            patterns.append(ONBOARDING_NAMED_COPY)
        if SHARED_CONTROL.search(source):
            patterns += [SHARED_CONTROL_COPY, BANNER_COPY]
        elif settings_copy_source(path):
            patterns.append(SETTINGS_NAMED_COPY)
        found = []
        for match in (match for pattern in patterns for match in pattern.finditer(source)):
            try:
                # Swift interpolation and multiline/raw literals require Xcode's compiler extraction.
                key = json.loads(match.group(1))
            except json.JSONDecodeError:
                continue
            if key.strip():
                found.append((key, match.start()))
        for match in LIST_ITEM_NAMES.finditer(source):
            item, items = match.groups()
            found.extend((key, match.start()) for key in (f'Search {items}', f'Search %@ {item}', f'Search %@ {items}'))
        for key, position in found:
            if key not in strings:
                line = source.count('\n', 0, position) + 1
                relative = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path.relative_to(source_root)
                missing[key].append(f'{relative}:{line}')
    return missing


# Where a catalog key can be looked up from. Tests and scripts are left out on purpose: a key that only they
# name has no user in the product.
APP_DIRECTORIES = ('Sources', 'Vendor', 'Integrations', 'Tools', 'tools')
SWIFT_OPENING = re.compile(r'//|/\*|(#*)("""|")')
SWIFT_ESCAPES = {'n': '\n', 't': '\t', 'r': '\r', '0': '\0', '"': '"', "'": "'", '\\': '\\'}
CONCATENATION = re.compile(r'(?:\s|//[^\n]*\n|/\*.*?\*/)*\+(?:\s|//[^\n]*\n|/\*.*?\*/)*(?=#*")', re.DOTALL)
# A printf argument as it stands in a key. SwiftUI writes one for every interpolation of its literals.
KEY_ARGUMENT = r'%(?:\d+\$)?(?:#@[^%@\s]+@|[-+#0]*\d*(?:\.\d+)?(?:ll|l|h|z)?[@diuoxXfFeEgGaAcCsSp])'
# A helper that puts a fixed prefix before the words it is given: name of the helper -> prefix. In the files that
# name the helper, a literal also uses the key with the prefix.
PREFIXED_COPY = {'MobileCloudCopy': 'cloud.'}
# Keys that no literal names because the program assembles them while it runs: key -> why it stays.
ASSEMBLED_KEYS = dict.fromkeys(('Ocean', 'Violet', 'Rose', 'Mint', 'Amber'),
                               'Name of an overlay tint, made from the stored value with `capitalized`.')


def swift_string(source, position, hashes, quote, found):
    """Read the literal that starts at `position`, after its opening quote. Returns (parts, end), where a None
    part is an interpolation, or None when this is not a literal. Literals inside interpolations go to `found`."""
    closing = quote + hashes
    escape = '\\' + hashes
    multiline = quote == '"""'
    indentation = ''
    if multiline:
        last_line = re.compile(r'\n([ \t]*)' + re.escape(closing)).search(source, position)
        if not last_line or not source.startswith('\n', position):
            return None
        indentation = last_line.group(1)
        position += 1 + len(indentation) if source.startswith(indentation, position + 1) else 1
    stop = re.compile(re.escape(escape) + '|' + re.escape(closing) + r'|\n')
    parts, text = [], []
    while True:
        match = stop.search(source, position)
        if not match:
            return None
        text.append(source[position:match.start()])
        position = match.end()
        if match.group() == closing:
            break
        if match.group() == '\n':
            if not multiline:
                return None
            if source.startswith(indentation, position):
                position += len(indentation)
            if re.compile(r'[ \t]*' + re.escape(closing)).match(source, position):
                position = source.index(closing, position) + len(closing)
                break
            text.append('\n')
            continue
        character = source[position:position + 1]
        continuation = re.compile(r'[ \t]*\n').match(source, position) if multiline else None
        unicode_escape = re.compile(r'u\{([0-9a-fA-F]{1,8})\}').match(source, position)
        if character == '(':
            parts += [''.join(text), None]
            text = []
            position = swift_code(source, position + 1, found, inside_interpolation=True)
        elif continuation:
            position = continuation.end()
            if source.startswith(indentation, position):
                position += len(indentation)
        elif unicode_escape:
            text.append(chr(int(unicode_escape.group(1), 16)))
            position = unicode_escape.end()
        else:
            text.append(SWIFT_ESCAPES.get(character, character))
            position += 1
    parts.append(''.join(text))
    return parts, position


def swift_code(source, position, found, inside_interpolation=False):
    """Append the parts of every literal to `found`, joined ones also as a whole. Returns where the code ends."""
    depth = 0
    joined = None  # (end of the previous literal, parts of the concatenation up to it)
    token = re.compile(SWIFT_OPENING.pattern + (r'|[()]' if inside_interpolation else ''))
    while True:
        match = token.search(source, position)
        if not match:
            return len(source)
        position = match.end()
        opening = match.group()
        if opening == '(':
            depth += 1
        elif opening == ')':
            if not depth:
                return position
            depth -= 1
        elif opening == '//':
            end = source.find('\n', position)
            position = len(source) if end < 0 else end
        elif opening == '/*':
            end = source.find('*/', position)
            position = len(source) if end < 0 else end + 2
        else:
            literal = swift_string(source, position, match.group(1), match.group(2), found)
            if literal is None:
                continue
            parts, position = literal
            found.append(parts)
            between = joined and CONCATENATION.match(source, joined[0])
            if between and between.end() == match.start():
                parts = joined[1][:-1] + [joined[1][-1] + parts[0]] + parts[1:]
                found.append(parts)
            joined = (position, parts)


def key_pattern(parts):
    """A regular expression for the keys an interpolated literal can look up."""
    # With words around it an interpolation can stand for anything. Without them that would match every key,
    # so it stands only for the argument SwiftUI writes into the key.
    worded = sum(character.isalpha() for part in parts if part for character in part) >= 3
    filler = '.*?' if worded else KEY_ARGUMENT
    return ''.join(filler if part is None else re.escape(part).replace('%', '%%?') for part in parts)


def resource_strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for key, item in value.items():
            yield key
            yield from resource_strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from resource_strings(item)


def unused_keys(strings, source_roots=None, allowed=None):
    """Catalog keys that no Swift literal and no resource of the application names."""
    source_roots = source_roots or [ROOT / name for name in APP_DIRECTORIES if (ROOT / name).is_dir()]
    allowed = ASSEMBLED_KEYS if allowed is None else allowed
    used, patterns = set(allowed), set()
    # 'Tools' and 'tools' are one directory on a case-insensitive disk. Build folders such as .build are not the app's.
    for path in sorted({path.resolve() for root in source_roots for path in root.rglob('*')
                        if not any(part.startswith('.') for part in path.relative_to(root).parts)}):
        if path.suffix == '.swift':
            source = path.read_text()
            found = []
            swift_code(source, 0, found)
            prefixes = [''] + [prefix for helper, prefix in PREFIXED_COPY.items() if helper in source]
            for parts in found:
                if len(parts) == 1:
                    used.update(prefix + parts[0] for prefix in prefixes)
                else:
                    patterns.add(key_pattern(parts))
            for item, items in LIST_ITEM_NAMES.findall(source):
                used.update((f'Search {items}', f'Search %@ {item}', f'Search %@ {items}'))
        elif path.suffix == '.json' and path.is_file():
            used.update(resource_strings(json.loads(path.read_text())))
        elif path.suffix == '.plist' and path.is_file():
            used.update(resource_strings(plistlib.loads(path.read_bytes())))
        elif path.suffix == '.strings' and path.is_file():
            used.update(json.loads(f'"{value}"') for value in re.findall(r'=\s*"((?:[^"\\]|\\.)*)"\s*;', path.read_text()))
    candidates = [key for key, entry in strings.items()
                  if key and key not in used and entry.get('shouldTranslate') is not False]
    expressions = [re.compile(pattern, re.DOTALL) for pattern in sorted(patterns)]
    return [key for key in candidates if not any(expression.fullmatch(key) for expression in expressions)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--catalog', type=pathlib.Path, help='Validate one catalog; skip source coverage.')
    args = parser.parse_args()
    paths = [args.catalog] if args.catalog else sorted(CATALOGS.glob('*.xcstrings'))
    if not paths:
        raise ValueError('No Apple String Catalogs found')
    for path in paths:
        strings, plurals = validate_catalog(path)
        if not args.catalog and path.stem == 'Localizable':
            missing = missing_literal_keys(strings)
            if missing:
                details = '\n'.join(f'{key!r}: {", ".join(locations)}' for key, locations in missing.items())
                raise ValueError(f'Explicit UI keys are missing from Localizable.xcstrings:\n{details}')
            unused = unused_keys(strings)
            if unused:
                details = '\n'.join(repr(key) for key in unused)
                raise ValueError(f'{len(unused)} keys of Localizable.xcstrings have no user in the application. '
                                 f'Delete them, or record a key assembled at run time in ASSEMBLED_KEYS:\n{details}')
        print(f'{path.name}: {len(strings)} keys, complete English/Russian units, {plurals} native plural entries; format arguments preserved.')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError) as error:
        print(f'Localization validation failed: {error}', file=sys.stderr)
        sys.exit(1)
