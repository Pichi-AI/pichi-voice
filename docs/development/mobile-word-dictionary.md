# Word dictionary on iPhone and iPad

A person taps a wrong word in a finished transcript and picks the right one. The app corrects the
recording, remembers the word and writes it right in later recordings. Ready-made dictionaries do the
same for a whole field: medicine, companies and brands, office talk.

This is not the word list of private data cleanup, which hides words. The two share no storage and no
code.

## What a person sees

| Place | Behaviour |
| --- | --- |
| A word in a transcript | A tap opens a menu beside the word, which stays in sight: up to three suggestions, **Correct** to type another spelling in place, and **Change Back to** when the word was corrected before |
| A word while the recording plays | The phrase being heard is highlighted in the accent colour of the app. A tap plays from the tapped word instead of opening the menu; words are corrected once playback stops |
| Several words | Native text selection, then **Correct** in the system menu |
| After a correction | One line at the bottom for ten seconds: **Saved to Dictionary** when the app learned a word, otherwise why it learned nothing or less (an ordinary word, a number, a word that was there already), the number of places when there are several, **Undo** and at most one offer (correct the same word elsewhere, or turn on the dictionary that knows it). With VoiceOver or Switch Control a line that offers something stays until it is closed |
| Corrected words | A dotted underline. The recognized word stays one tap away. Neighbours are separate places, also when they were corrected together |
| A recording that is still transcribed or waits for that | The text recognized so far can only be read. A tap on a word says when it can be corrected |
| More menu of a recording | **Correct with Dictionary** applies the dictionaries that are on to an older recording as one step with one undo |
| Settings, Dictionary | Ready-made dictionaries with a switch each, **Load from File**, and the person's own words |
| A dictionary in that list | A tap on its name shows its words under their first letters, with a search by any part of a word |

Search keeps all substring matches, ignoring case and treating ё like е and a curly apostrophe like a
straight one. Only an empty result can show **Similar words**. The section lists up to five existing
spellings at the smallest edit distance in the original order. A query needs at least four letters.
Seven characters or fewer allow one edit and longer words allow two. Numbers and identifiers such as
C++ remain available by substring. Suggestions have no effect on transcripts, learned words or audio.

Saving needs no confirmation. Undo takes back the text together with the spelling and the sound the dictionary learned from that
correction, also after the page of the recording was left or other recordings were corrected. Words the person added
or changed since then stay.

## One dictionary for every speech model

The mobile models return only text: no alternatives, no confidence and no way to hint a word. So the
dictionary is a text step after recognition and knows nothing about the model that ran. A second step
[listens](#words-known-by-their-sound) for the person's own words behind the finished text.

`WordDictionaryCorrector` changes a word when one of these holds:

1. The dictionary lists the heard spelling (`heard_as`), in any of its case forms. A spelling that begins with a word
   in parentheses holds only right after that word, see [names](#names-that-are-said-in-russian-and-written-otherwise).
2. The speech is Russian, the heard word is not an existing Russian word
   (`PichiRussianMorphology`), and exactly one dictionary word sounds clearly closest to it. Only
   vowels, voiced and voiceless pairs, signs, doubled letters and drawled vowels (`омиепразол`) may differ. The
   allowed distance grows with the length of the word; words under six letters are never guessed.
3. Two neighbouring words, at least one of them unknown, sound like one dictionary word only together
   (`при габалин`, прегабалин). Two existing words have to be spelled just like it (`ноль паза`, Нольпаза).

A lost or different consonant is never guessed, however long the word is. It usually makes another name: `спондилодез` is an
operation and not a misheard спондилёз, `суфентанил` is not фентанил, and Левченко is not Шевченко. Such a word is suggested
after a tap. Mishearings that recognition was seen to write, such as `аметрозол`, are listed in the ready-made dictionary.

The case ending that was said is kept. A word listed in any form protects its other right forms, so
`нейросети` stays next to a listed `нейросетей`. A word that was heard right is written as listed, `ксарелто` as
Ксарелто, unless it is an ordinary word: `заря` stays also when the person listed Заря. A word listed in small letters
says nothing about capital ones, so `МРТ` stays for a listed `мрт`. A name of two words is declined in both: `Нины
Ефремцевой` is right for a listed Нина Ефремцева. The letter `ё` comes back from the list, also in `Соловьев` with a
capital letter, and is never taken away. A word of the person's own
is always right and wins over a ready-made one, also in its spelling: with SLACK and СберБанк among the person's words `слак`
becomes SLACK and `в сбер банке` becomes `в СберБанке`. A rule of the person for one word applies inside a ready-made name
that was heard right as well: whoever has `особом` for `детском` gets `в особом мире` and not `в Детском мире`. Labels that cleanup leaves, such as `[ИМЯ]`, are never touched.

A name may hold signs that were not heard: `.NET` for `net`, `Booking.com` for `booking`. Where the signs, and the words that go
with them, stand beside the heard word already, they belong to the place and are not written twice, so a text corrected twice
reads like one corrected once. The same goes for what a person types: `0,25` for the `5` of `0,5` makes `0,25`. Only whole words
and signs belong to the place, a quote or a bracket only together with its pair, and no words without a sign among them.

A listed name with signs between its parts is one word: `mymeet.ai` holds no AI, and `и Cloud.ru` no iCloud. Where it stands in
the text, its letters become those of the list (`booking.COM`, Booking.com), but the quotes of a listed `«Дом.РФ»` are not
added unless the list says that it is heard without them. An address with `@`, `://` or `www.` is never changed, in either
alphabet: `hr@mail.ru`, `www.ozon.ru` and `https://зум.рф` stay, though HR, Ozon and Zoom are listed. Any other address keeps
its Latin letters: `lumeko.example` stays for a person whose own word is Лумеко. A Russian letter among Latin ones stays there
too, because it makes another address.

A short way to say a name is not completed where the rest of the name follows: `юникредит` is ЮниКредит Банк, and
`юникредит банках` becomes `ЮниКредит банках`. A name that was said whole keeps all its words before another `банкам`.

Recognition writes some names in digits and letters of its own choice:

- Numbers come in digits, also the one a name begins with. `0 паза` is Нольпаза when both halves together sound
  just like it, and so is `0 паз`, where the end was lost. Doses, dates and decimals stay as they are. A number before
  an existing word counts it: `3 соли` are not Трисоль. A number after a word is its dose and never a part of its name.
- A word in both alphabets at once (`Asпениti`) is compared by the way it sounds, and `Zoomе` with a Russian ending is
  Zoom. A name written right after the word
  before it is set apart where the alphabet changes (`гарантиейAsпениti`) or a capital letter stands inside
  (`нашУрсосан`). Without such a sign only the exact word is taken for one (`иаторвастатин`).
- In Russian speech a word in one alphabet is compared with the listed words of the other as well: `Aspenity` is
  Аспенити and `Кубернетис` is Kubernetes. There is no list of existing English words here, so one of the two has to
  sound twice as close as usual: `accused` is not Аккузид, and `Aspirin` is аспирин. A heard word in Latin letters
  stands in no Russian case: `Sergey` is Сергей, and `Ivanov` is not Иван. For the same reason an English word beside
  another one is not compared and keeps its small letters: `keep it simple` holds no IT, and neither does `It depends`.
  Only two names with capital letters that are both listed, such as `Sergey Efremtsev`, are compared all the same.

### Names that are said in Russian and written otherwise

A name in Latin letters, and one that ends in a digit or a capital letter, is written the same in every case: Slack,
Битрикс24, НДС. Only an abbreviation that is said as a word takes endings, `отправь СДЭКом`, and the list tells so by
repeating it in small letters: `СДЭК,сдэк`. `heard_as` also tells how such a name is said. From that the app knows

- all its singular cases: `в слаке` and `из слака` are both Slack. Several things are no name any more, so `айфоны`
  stays, unless the list gives the plural, such as `гугл доки` for Google Docs. A tap offers the name in both cases;
- how it sounds: a heard word of six sounds or more is compared with the listed ways to say the name as well.

Recognition also splits a word it does not know. A listed phrase takes the case of its last word, `в гит хабе`, with one
exception: when it consists of an ordinary word after a preposition or a conjunction, other cases are ordinary speech.
`О зон` is Ozon, and `о зоне отдыха` stays. A listed phrase that spells a form of its word gives that form:
`ивент,и вент|и венты` writes `ивенты` for the second one.

Without `heard_as`, `Кубернетиса` is written right only after it was corrected once.

Many names are ordinary words too. The list decides how they are treated:

| A row | What it does |
| --- | --- |
| `Лента` | The ordinary word stays. A tap on it offers the name first |
| `Газпром,газпром` | The variant repeats the word in small letters: it is always the name, in every case |
| `Магнит,(в) магните` | The name only right after that one word, so `магнит на холодильнике` stays. Such a name is not matched in any other way. Beside the small letters it guards one form: with `ГОСТ,гост\|(в) госте` the guest in `о госте` stays |
| `Ozon,озон\|озона\|озону` | A variant that is an ordinary word is replaced in exactly this form, so its cases are listed one by one |
| `вебинар` | Protects a right word that sounds like a listed neighbour, here Webinar.ru |

Spaces and hyphens part the words of a name alike: `контур-толк` is the listed `контур толк`, and the last word takes the
case that was said. A listed verb is known in its other forms: `задеплоить` covers `задеплоили`, and `пофиксить` covers
`пофикшу`. An adjective is no form of a noun, so `продакшенный` stays beside `продакшен`, and an existing name such as
`Самаре` is no case form of a mishearing.

When the model chose the language itself, the first forty turns in Cyrillic letters tell whether the recording is
Russian: at least half of their Cyrillic words exist in Russian, and fewer than a quarter have letters Russian does
not use. So an answer of one misheard word is corrected like the rest, also when the talk began in English. A short
recording in Bulgarian can still be taken for Russian, and so can a Ukrainian answer within a Russian talk.

Suggestions after a tap use the same comparison with wider limits and may come from the other alphabet,
because the person decides. They also include the names of the participants. A dictionary that is off offers
only a word it would have written by itself. A form nobody listed or said is never offered.

The step runs once, on the final text of a recording, before private data cleanup. The recording screen shows live text
written by the same dictionary (`MobileLiveTranscript`). Only the picture changes there: each turn is corrected by itself, so
a word that was split between two turns is put right at the end. A recording with private data cleanup shows live text as is.

### Names no list knows

GigaAM writes a name it never learned by ear, another way almost every time: `ГИГМ`, `GигM` and `GGM` for GigaAM. The real
spelling checker of iOS calls all of these, and GigaAM itself, ordinary words. So capitals inside a word and letters of both
alphabets decide before the checker does (`WordSounds.isCoined`, `isSpelledByEar`): such a word is learned with its spelling.
An own word with a capital inside is also found by its consonants alone, but only behind a word that is spelled by ear.

## Words known by their sound

`MobileWordSounds` uses the store and the features of the [acoustic dictionary of the Mac](gigaam-dictionary.md). The features
are computed from the sound and not by a speech model, so a word learned beside one model is known beside every other.

- **Learning.** After a correction is saved, the word is cut out of the recording by the times of its rows and its features are
  added to the entry. Further corrections of the word add samples. Nothing is kept when saving sound is off, the sound was
  deleted, voices are masked or private data is cleaned up, when the row holds other words too, or when the word lies across
  two parts of the recording. The line under the text says when a sound was saved. A missing sound never stops a correction.
- **Recognizing.** Once the text of a recording is finished and shown, `MobileSoundCorrections` compares its unknown words with
  the samples and corrects what it finds as one step with one undo. It holds up neither live text nor the end of a recording,
  and a recording that begins meanwhile goes first. An app that reads through the Local API sees such a correction when it
  asks for the recording again.
- **What is compared.** Only a row with one word that no list of words, no dictionary and no person knows. Ordinary words are never
  touched, whatever they sound like. The distance has to be 0.10 or less, and 0.06 for a word written like a name, which may be
  somebody else's. Another own word must not be as near. A Russian word is written only where it ends like the word heard.
- **Forgetting.** Undo, removing a word and removing its sample take the sound along. A word that is renamed keeps it.

The limits were measured on 2026-12-30, see `MobileWordSoundMatcher`. Not recovered: a word that recognition
split into several rows, and one of which it wrote only a letter or two.

## Live text for other apps

An app that reads a recording through the [Local API](local-api-ios.md) gets its words written right at once: a
hint for a doctor cannot wait for the end of the visit. `MobileLocalAPISessionLog` keeps the rows and the draft as
they were heard and passes what it sends through `MobileWordDictionary.liveCorrection`.

- A phrase is corrected as a whole, so a word that was split between two rows is found. The draft after it is
  corrected by itself.
- The last word of a draft may be only the beginning of one. It is written right at once when nothing else begins
  like it: no Russian word, no word of the dictionaries and no listed mishearing. So `парацетам` waits for the next
  word or a full stop, because парацетамол begins with it; otherwise the draft would show Пирацетам for a moment.
- The dictionaries are read when the recording starts, and stay as they were then. Nothing waits for them: words
  heard before that are sent once more, written right.
- When the model chooses the language itself, the last twenty rows and the phrase tell whether it is Russian.
- In a recording with private data cleanup live text stays as heard. Cleanup has already run on it, and a dictionary
  could write a name right that cleanup had missed only because it was misheard. The final text is corrected first
  and cleaned after that.

One update may add 0.2 seconds at most, on the oldest supported tablet too. The correction runs in the update itself,
so nothing can arrive late or out of order. With the medicine dictionary on, drafts growing to 60 words took at most
0.8 ms of a Mac's time in ordinary and medical speech and 8 ms when no word was known. With 20,000 more words loaded, the
most a file may hold, that was 28 ms (release build, December 2026).
At the end of a recording the log says how many updates there were and how long the slowest one took, never the words.

## What a correction teaches

| The heard word | What the app remembers |
| --- | --- |
| Is no word at all (`пичи`, `Эфремцев`) | The right word and the mishearing: every other place and later recordings are corrected in any case form |
| Is an ordinary word (`печи`), an abbreviation or a name that sounds different | Only the right word. The other places stay and the line offers them, because the heard word may be right elsewhere |
| Was put back (**Change Back to**) | The mishearing is forgotten. The heard word becomes the person's own only when a dictionary that is on would still change it, or when it is a name |

Several words may be selected and written anew at once, and the right word may take more or fewer words than recognition
wrote. The app finds what was written for which heard words by their letters, as the cheapest way to make one text of
the other, and learns each match by itself: `ома премазол двадцать` corrected to `омепразол 20 мг` teaches `омепразол`
for `ома премазол`, and `иван питров` corrected to `Иван Петрович Петров` teaches `Петров` for `питров`. A name in
another alphabet is found by its sound, so `пичи` corrected to `ООО Pichi` or `Pichi Voice` teaches `Pichi`. When it holds
an ordinary word it is learned as a whole, because that word alone teaches nothing: `пул реквест` corrected to `pull request`.
A comma sets names apart: `Mac, Windows` are two.

Words with nothing in common are matched by their place, all of the heard ones with the typed ones. So `гит хаб` is
learned as `GitHub`, and `опять клод` corrected to `Claude` is learned as a whole too: the app cannot tell a word that
was erased from a part of a name, and recognition splits names often.

What is typed beside the right word stays in that place: a dose after a medicine, a company form before a name, a
comma. Other places and later recordings get the word alone. A word that was erased beside it had been heard right, so
later recordings keep it. When several words are corrected together and the app learns one of them, that one is
corrected in the other places too.

One ordinary word in place of another, an amount such as `850 мг`, a unit such as `мкг` and a shortening such as `т.д.`
teach nothing. A changed dose is meant for its place alone: `метфармин 500 мг` corrected to `метформин 1000 мг` teaches
`метформин`, and every other place keeps its dose.
Correcting the same place again replaces what it has taught, so a slip or a wrong suggestion leaves no trace. When one
of the person's own words turns out to be misspelled by a letter, the correction renames it. The capital letter of a
sentence is not taken for a part of the word when the dictionary or another place of the recording has the word small.

## File format

UTF-8 text. One correct word or phrase per line; an optional second column says how it is heard, with
variants separated by `|`. A file with that column starts with the heading `word,heard_as`. The file name is
the name of the dictionary.

```csv
word,heard_as
метформин,медформин|метфармин
Нурофен
```

A plain list of words without a heading works too. The app also reads tab or semicolon separated tables,
UTF-16 and Windows-1251, headings in Russian (`слово`, `слышится как`) and the dictionary exported by the
Mac app. A table with several filled columns needs a heading, otherwise its meaning would be a guess.
Bullets, list numbers, quotes around a word and trademark signs are dropped. Limits: 5 MB, 20,000 words, 80
characters in a word, 50 variants. A loaded file is checked and stored as a clean copy in the private profile;
the original is not needed again. A file with the same name replaces the one loaded before. A recording that is being
transcribed at that moment keeps the words it began with.

A ready-made dictionary of the app is the same kind of file in `Sources/Mobile/Resources`, named in
`MobileWordDictionary` and titled by `dictionary.<name>` in the String Catalog. It is off until the person
turns it on.

All dictionaries that are on work as one list, in the order of their file names, behind the person's own words. When two
of them know a word, the first one decides, so a word has to be written the same in all of them.

## The medicine dictionary

`medicine.csv` lists Russian names of medicines and clinical words. The names of medicines come from the
open data of Roszdravnadzor and from general knowledge; `MedicineDictionary-NOTICE.txt` names the source.
About eighty words are listed only to protect them: without them a right word such as `тиротропин` would
turn into its neighbour. The second column does the same for a misheard word that sounds closer to another name:
`процтамал` is парацетамол, not Простамол. Do not remove a rare word or a variant without repeating the measurements.

The list is a spelling aid. It is not a register of medicines and gives no medical advice.

## The dictionaries of companies and of office talk

`companies.csv` lists companies, brands and state services that are often mentioned in Russia. `office.csv` lists the
programs, services and words of office talk. Both were written from general knowledge, and no other list was copied;
`NameDictionaries-NOTICE.txt` says so.

A new row follows these rules:

- The name is written the way its owner writes it in running text: Т-Банк, ВкусВилл, Wildberries. Capital letters of a
  logo alone are left out. A slang word is written the way people write it most: `мерж`, `ресерч`, `фидбэк`.
- A variant is always replaced. An ordinary word, a town or a person's name is no variant, unless it follows a telling
  word in parentheses: `(в) телеге` is Telegram and `на телеге` a cart, `(в) хроме` is Chrome and `добавили хром` a metal.
  The exceptions are a few words that people who turn the dictionary on hardly use in their first meaning, such as `докер`,
  `андроид` and `озон`: they are said without a telling word so often that asking for one would lose most of them.
  A distortion that recognition writes is one only when it is no word of its own.
- Nothing is added that was not said: `тимс` is Teams, and Microsoft Teams is a row of its own.
- Letters read one by one, such as `эс эм эм`, are not listed. Recognition writes them as letters.
- A right word that a new row would change gets a row without variants.

`WordDictionaryNamesTests` checks that the files agree with each other. Run a new variant over real speech and over a list
of names before it is added: one short word can spoil more places than a hundred rows repair.

## Storage and privacy

- Own words are the existing `SettingsStore.customDictionaryEntries` of the private profile.
- Loaded files live in `Dictionaries` of the private profile and are removed with it. Which dictionaries
  are on is the setting `EnabledWordDictionaries`.
- Everything works offline. Words are never logged or sent.
- A row of the transcript keeps what was recognized in `MeetingTranscriptSegment.heardText`. Speakers, time and
  the revision of the row stay as they are.
- A corrected word shows at once and is saved behind the page. Copy and export wait for that save, so they give the
  words on the screen. A change of the account waits for it too, so a word is never remembered without its correction.
- Recognition often gives every word a row of its own. Several rows corrected into one word keep it in the row
  where it begins; the others become empty and stay marked by `heardText`. Reading and export skip them and
  put the next word where it would stand without them. A row emptied by text normalization on the Mac has no
  such mark and joins its neighbours as before.
- With private data cleanup on, the recognized wording is forgotten. Only a mark remains in a row that was emptied
  or now holds a sign, such as `%`. What was heard there is then known only from the corrections the open app still
  remembers. A protected copy is refused while a row still holds recognized wording.
- Cleanup never runs beside a recording or a transcription, so the words of a protected recording are corrected when
  those end.

## Code

| Piece | Place |
| --- | --- |
| File format, sounds, case forms, search, corrections, learning, words of a paragraph | `Sources/Fluid/Services/WordDictionary` |
| Lookup of existing Russian words | `Vendor/RussianMorphology`, `RussianLexicon` |
| Step after recognition | `MeetingProcessingPipeline.wordCorrectionProvider` |
| Saving and undoing a correction | `MeetingSessionCoordinator.correctTranscriptWords`, `undoTranscriptCorrection` |
| Library of the profile | `Sources/Mobile/MobileWordDictionary.swift` |
| An opened recording, its text and the notice | `MobileTranscriptWords.swift`, `MobileTranscriptText.swift`, `MobileTranscriptNotice.swift` |
| Settings page | `MobileWordDictionarySettings.swift` |

The shared step is off unless a provider is given, so the Mac keeps its behaviour. The reasons for a
separate step are recorded in [Upstream strategy](upstream.md#deliberate-pichi-extensions).

A dictionary is read and indexed once, off the main thread, when a recording or a tap first needs it.

## Tests

| What | Where |
| --- | --- |
| Rules, file format, learning, saving, privacy, the ready-made dictionaries | `Tests/FluidDictationIntegrationTests/Features/Dictionary` |
| Shared spelling index and edit distance | `DictionarySpellingIndexTests`, `DictionaryCorrectionEditDistanceTests` |
| Search with typing, a miss, a suggestion and clearing the query | `MobileWordCorrectionUITests/testDictionarySearchShowsReadOnlySimilarWordsOnlyAfterAMiss` |
| Live text for other apps | `Tests/MobileIntegrationTests/MobileLocalAPITests.swift`, `MobileKioskRecordingTests.swift` |
| Library, opened recording, text view | `Tests/MobileIntegrationTests/MobileWordDictionaryTests.swift`, `MobileTranscriptWordsTests.swift`, `MobileTranscriptTextTests.swift` |
| The whole path on iPhone and iPad | `Tests/MobileUITests/MobileWordCorrectionUITests.swift` with the `word-correction` set of `scripts/dev/stage-mobile-ui-fixtures.py` |
