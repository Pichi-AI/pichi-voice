@testable import FluidVoice_Debug
import XCTest

final class TranscriptWordsTests: XCTestCase {
    // MARK: - Pointing at a word

    func testATapFindsTheWholeWordAndNothingBetweenWords() {
        let words = self.words(["Назначили", "Де-Нол,", "[ИМЯ]", "пьёт."])
        XCTAssertEqual(words.text, "Назначили Де-Нол, [ИМЯ] пьёт.")
        XCTAssertEqual(self.word(in: words, at: "значили"), "Назначили")
        XCTAssertEqual(self.word(in: words, at: "Нол"), "Де-Нол")
        XCTAssertEqual(self.word(in: words, at: ","), "Де-Нол", "The end of a word still belongs to it")
        XCTAssertNil(self.word(in: words, at: " [ИМЯ"))
        XCTAssertNil(self.word(in: words, at: "МЯ]"), "A label left by cleanup is no word")
    }

    func testASelectionGrowsToWholeWords() {
        let words = self.words(["Пьёт дапа", "глифлозин", "утром."])
        XCTAssertEqual(words.words(in: self.range("па глиф", in: words)).map { String(words.text[$0]) }, "дапа глифлозин")
        XCTAssertNil(words.words(in: words.text.index(before: words.text.endIndex)..<words.text.endIndex))
    }

    func testAWordBelongsToTheRowItBeginsIn() {
        let words = self.words(["Нужна Аква", "Марис", "", "утром."])
        for (word, row) in [("Нужна", 0), ("Аква", 0), ("Марис", 1), ("утром", 3)] {
            XCTAssertEqual(words.row(at: self.range(word, in: words).lowerBound), words.rows[row].id, word)
        }
        XCTAssertNil(words.row(at: words.text.endIndex))
        let other = TranscriptWords(text: "другой текст", rows: words.rows)
        XCTAssertNil(other.row(at: other.text.startIndex), "These rows do not make the text")
    }

    func testASentenceStartsAfterItsEndOnly() {
        let words = self.words(["«Ксарелто» пил.", "Да, «Эликвис» тоже"])
        XCTAssertTrue(words.startsSentence(at: self.range("Ксарелто", in: words).lowerBound))
        XCTAssertTrue(words.startsSentence(at: self.range("Да", in: words).lowerBound))
        XCTAssertFalse(words.startsSentence(at: self.range("Эликвис", in: words).lowerBound))
    }

    // MARK: - What recognition wrote

    func testShowsWhatWasHeardAtEveryCorrectedPlace() {
        XCTAssertEqual(self.changes(["Пьёт", "амлодипин,", "и", "статины"], heard: [nil, "амлодепин,", nil, nil]), ["амлодипин < амлодепин"])
        XCTAssertEqual(self.changes(["Пьёт", "дапаглифлозин", "", "утром"], heard: [nil, "дапа", "глифлозин", nil]), ["дапаглифлозин < дапа глифлозин"])
        // One row can hold a whole sentence, corrected in two places, and two neighbours are two corrections.
        XCTAssertEqual(
            self.changes(["Амлодипин и метформин вечером."], heard: ["Амлодепин и метфармин вечером."]),
            ["Амлодипин < Амлодепин", "метформин < метфармин"]
        )
        XCTAssertEqual(self.changes(["Ксарелто Эликвис"], heard: ["ксарелта эликвес"]), ["Ксарелто < ксарелта", "Эликвис < эликвес"])
        XCTAssertEqual(self.changes(["Без изменений"], heard: [nil]), [])
    }

    /// A tap marks one of them, and what is typed there leaves the other alone.
    func testNeighboursAreCorrectedApart() {
        let apart = ["прегабалин < при габалин", "омепразол < омепрозол"]
        XCTAssertEqual(self.changes(["прегабалин, омепразол"], heard: ["при габалин, омепрозол"]), apart)
        XCTAssertEqual(self.changes(["прегабалин омепразол."], heard: ["при габалин омепрозол."]), apart)
        XCTAssertEqual(self.changes(["прегабалин,", "", "омепразол"], heard: ["при", "габалин,", "омепрозол"]), apart)
        // As many words as before are no pairs yet.
        XCTAssertEqual(
            self.changes(["прегабалин, Аква Марис"], heard: ["при габалин, аквамарис"]), ["прегабалин < при габалин", "Аква Марис < аквамарис"]
        )
        XCTAssertEqual(self.changes(["Node.js", "", ".NET", ""], heard: ["ноут", "джс", "дот", "нет"]), ["Node.js < ноут джс", ".NET < дот нет"])
        // One of two neighbours that were heard alike became another word.
        XCTAssertEqual(self.changes(["Хасанов Аква Марис"], heard: ["аквамарис аквамарис"]), ["Хасанов < аквамарис", "Аква Марис < аквамарис"])
        XCTAssertEqual(self.changes(["Ромашка! амлодипин"], heard: ["амлодепин! амлодепин"]), ["Ромашка < амлодепин", "амлодипин < амлодепин"])
        XCTAssertEqual(self.changes(["врач — да, Эликвис"], heard: ["эликвиз, эликвиз"]), ["врач — да < эликвиз", "Эликвис < эликвиз"])
        // A mark alone is no neighbour.
        XCTAssertEqual(self.changes([", прегабалин омепразол"], heard: ["- при габалин омепрозол"]), [", прегабалин < - при габалин", "омепразол < омепрозол"])
    }

    /// Nobody can point at a sign or at a word that is gone, so the word before stands for both.
    func testARowLeftWithoutAWordIsShownWithTheWordBefore() {
        XCTAssertEqual(self.changes(["да", "", "конечно"], heard: [nil, "да", nil]), ["да < да да"])
        XCTAssertEqual(self.changes(["на", "20", "%", "больше"], heard: [nil, nil, "процентов", nil]), ["20 % < 20 процентов"])
        XCTAssertEqual(self.changes(["—", "да"], heard: ["ну", nil]), [], "No word stands before")
        // Cleanup leaves only a mark there, and nothing can be put back.
        XCTAssertEqual(self.changes(["20", "%", "да", ""], heard: [nil, "", nil, ""]), [])
    }

    func testAWordTypedBeforeADashAfterAnErasedOne() {
        XCTAssertEqual(
            self.changes(["Это", "Иванов", "", "", "Петров — завода"], heard: [nil, nil, "—", "директор", "завода"]),
            ["Иванов < Иванов — директор", "Петров — завода < завода"]
        )
        XCTAssertEqual(self.changes(["Петров — завода"], heard: ["— директор завода"]), ["Петров — < — директор"])
    }

    func testAWordThatCameOrWentIsShownWithItsNeighbour() {
        XCTAssertEqual(self.changes(["пьёт Ксарелто 20 мг утром"], heard: ["пьёт Ксарелто утром"]), ["Ксарелто 20 мг < Ксарелто"])
        XCTAssertEqual(self.changes(["пьёт Ксарелто утром"], heard: ["пьёт Ксарелто 20 утром"]), ["Ксарелто < Ксарелто 20"])
        XCTAssertEqual(self.changes(["вот пьёт утром"], heard: ["пьёт утром"]), ["вот пьёт < пьёт"])
        XCTAssertEqual(self.changes(["вот пьёт сок утром"], heard: ["пьёт утром"]), ["вот пьёт сок < пьёт"])
        XCTAssertEqual(self.changes(["да, очень хорошо"], heard: ["да, хорошо"]), ["да, очень < да,"])
        XCTAssertEqual(self.changes(["Ксарелто", ""], heard: ["-", "…"]), [], "Nothing was heard there")
    }

    func testACorrectedPlaceIncludesTheMarksThatCameWithIt() {
        XCTAssertEqual(
            self.changes(["Node.js", "и", ".NET", "и", "C#", "и", "pichi.ai"], heard: ["ноут джс", nil, "дот нет", nil, "си шарп", nil, "пичи ай"]),
            ["Node.js < ноут джс", ".NET < дот нет", "C# < си шарп", "pichi.ai < пичи ай"]
        )
        XCTAssertEqual(self.changes(["Звонил «Эфремов», да"], heard: ["Звонил Ефремов, да"]), ["«Эфремов» < Ефремов"])
        XCTAssertEqual(self.changes(["Эфремов директор"], heard: ["Ефремов, директор"]), ["Эфремов < Ефремов,"])
        // Only the marks were changed.
        XCTAssertEqual(self.changes(["Да! Конечно, пойдём"], heard: ["Да. Конечно пойдём"]), ["Да! < Да.", "Конечно, < Конечно"])
        XCTAssertEqual(self.changes(["да - очень хорошо"], heard: ["да - хорошо"]), ["да - очень < да -"], "A dash alone is no word to point at")
        XCTAssertEqual(self.changes(["и C#, и"], heard: ["и c#, и"]), ["C# < c#"], "This sign belongs to the word")
    }

    /// A mark that joins two words or stands between them goes back together with them.
    func testOnePressPutsBackWhatWasHeard() {
        for (heard, shown, place) in [
            ("пишем на node js сегодня", "пишем на Node.js сегодня", "Node.js"), ("встреча в 10 30 утра", "встреча в 10:30 утра", "10:30"),
            ("работает 24 7 без", "работает 24/7 без", "24/7"), ("договор с ООО Ромашка подписан", "договор с ООО «Ромашка» подписан", "«Ромашка»"),
            ("тест A B готов", "тест A/B готов", "A/B"), ("тест A/B готов", "тест A B готов", "A B"), ("бизнес план готов", "бизнес-план готов", "бизнес-план"),
        ] {
            let words = self.words([shown], heard: [heard])
            XCTAssertEqual(words.changes.map { String(words.text[$0.range]) }, [place], shown)
            let edits = words.changes.first.flatMap { words.edits([.init(range: $0.range, text: $0.heard)]) }
            XCTAssertEqual(edits?.map(\.text), [heard], shown)
        }
    }

    func testACorrectedPlaceIsOneWordToPointAt() {
        let words = self.words(["Нужна", "Аква Марис"], heard: [nil, "аквамарис"])
        XCTAssertEqual(self.word(in: words, at: "Марис"), "Аква Марис")
        XCTAssertEqual(words.heard(at: self.range("Аква Марис", in: words)), "аквамарис")
        XCTAssertEqual(words.heard(at: self.range("Нужна Аква Марис", in: words)), "Нужна аквамарис")
        XCTAssertEqual(words.heard(at: self.range("Нужна", in: words)), "Нужна")
    }

    // MARK: - Correcting

    func testAnUnknownWordIsCorrectedInTheWholeRecording() {
        let recording = [["Допаглифлозин", "пьёт."], ["Нет", "допаглифлозина,", "есть", "допаглифлозин."]]
        let fix = self.fix("Допаглифлозин", to: "Дапаглифлозин", in: recording, own: [.init(text: "дапаглифлозин", heardAs: ["допаглифлозин"])])
        XCTAssertEqual(fix.texts, [["Дапаглифлозин", "пьёт."], ["Нет", "дапаглифлозина,", "есть", "дапаглифлозин."]])
        XCTAssertEqual(fix.places, 3)
        XCTAssertEqual(fix.others, 0)
    }

    func testAnOrdinaryWordIsCorrectedOnlyWhereThePersonPointed() {
        let recording = [["Позвони в печи."], ["Стоит у печи.", "Печи тоже."]]
        let one = self.fix("печи", to: "Pichi", in: recording, own: [.init(text: "Pichi")])
        XCTAssertEqual(one.texts, [["Позвони в Pichi."], ["Стоит у печи.", "Печи тоже."]])
        XCTAssertEqual(one.others, 2)
        let all = self.fix("печи", to: "Pichi", in: recording, own: [.init(text: "Pichi")], everywhere: true)
        XCTAssertEqual(all.texts, [["Позвони в Pichi."], ["Стоит у Pichi.", "Pichi тоже."]])
        XCTAssertEqual([all.places, all.others], [3, 0])
    }

    func testEveryPlaceKeepsTheCapitalOfItsSentence() {
        let recording = [["Печи горят, стоят печи."], ["Печи тоже."]]
        let one = self.fix("Печи", to: "Свечи", in: recording, own: [])
        XCTAssertEqual(one.texts, [["Свечи горят, стоят печи."], ["Печи тоже."]])
        XCTAssertEqual(one.others, 2)
        // The word that was taught, not the way it was written at the start of a sentence.
        XCTAssertEqual(self.fix("Печи", to: "свечи", in: recording, own: [], everywhere: true).texts, [["Свечи горят, стоят свечи."], ["Свечи тоже."]])
    }

    func testAPlaceThatIsAlreadyRightIsNotCounted() {
        let name = self.fix("вера", to: "Вера", in: [["Пришла вера.", "Вера ушла, а Вера осталась."]], own: [])
        XCTAssertEqual(name.texts, [["Пришла Вера.", "Вера ушла, а Вера осталась."]])
        XCTAssertEqual(name.others, 0)
    }

    func testAPhraseCarriesItsWordsThroughTheRecording() {
        let own = [WordDictionaryFile.Word(text: "Эфремов", heardAs: ["Ефремов"])]
        let fix = self.fix("Иван Ефремов", to: "Иван Эфремов", in: [["Это Иван Ефремов."], ["Ефремов сказал да.", "Позвони Ефремову."]], own: own)
        XCTAssertEqual(fix.texts, [["Это Иван Эфремов."], ["Эфремов сказал да.", "Позвони Эфремову."]])
        XCTAssertEqual([fix.places, fix.others], [3, 0])
    }

    /// Two words are corrected together, and the app learns only one of them.
    func testALearnedPartOfAPhraseIsCorrectedInTheWholeRecording() {
        let recording = [["Пьёт амлодепин пять утром."], ["Амлодепин пять вечером, потом амлодепин отменили."]]
        let own: [WordDictionaryFile.Word] = [.init(text: "амлодипин", heardAs: ["амлодепин"])]
        let fix = self.fix("амлодепин пять", to: "амлодипин 5", in: recording, own: own)
        XCTAssertEqual(fix.texts, [["Пьёт амлодипин 5 утром."], ["Амлодепин пять вечером, потом амлодипин отменили."]])
        XCTAssertEqual([fix.places, fix.others], [2, 1], "The same words elsewhere are left to the person as a whole")
        let everywhere = self.fix("амлодепин пять", to: "амлодипин 5", in: recording, own: own, everywhere: true)
        XCTAssertEqual(everywhere.texts, [["Пьёт амлодипин 5 утром."], ["Амлодипин 5 вечером, потом амлодипин отменили."]])
        let another = self.fix("амлодепин пять", to: "амлодипины", in: recording, own: own)
        XCTAssertEqual(another.texts, [["Пьёт амлодипины утром."], recording[1]], "Another word was written")
        let erased = self.fix("амлодепин утром", to: "амлодипин", in: [["Пьёт амлодепин утром."], ["Потом амлодепин отменили."]], own: own)
        XCTAssertEqual(erased.texts, [["Пьёт амлодипин."], ["Потом амлодипин отменили."]], "Erased beside it, the other word stays elsewhere")
    }

    /// The other places take what was written for the heard words. A mark that belongs to them goes along, one typed beside does not.
    func testTheOtherPlacesTakeOnlyWhatWasHeardThere() {
        for (heard, written, other) in [
            ("минус 5", "-5", "-5"), ("т д", "т.д.", "т.д."), ("конечно", "конечно,", "конечно"), ("5.5", "5,5.", "5,5"),
            ("ома премазол", "омепразол 20 мг", "омепразол"), ("при габалин 75", "прегабалин 75 мг", "прегабалин 75"),
            // The number stands for a heard word that cannot be compared with it.
            ("амлодепин пять", "амлодипин 5 мг", "амлодипин 5 мг"),
        ] {
            let fix = self.fix(heard, to: written, in: [["Утром \(heard) было"], ["Потом \(heard) стало"]], own: [], everywhere: true)
            XCTAssertEqual(fix.texts, [["Утром \(other) было"], ["Потом \(other) стало"]])
        }
    }

    func testARepeatedPhraseIsCorrectedWithoutOverlapping() {
        let all = self.fix("да да", to: "да", in: [["да да, да да да ушёл"]], own: [], everywhere: true)
        XCTAssertEqual(all.texts, [["да, да да ушёл"]])
        XCTAssertEqual(all.places, 2)
        XCTAssertEqual(self.fix("да да", to: "да", in: [["да да, да да да ушёл"]], own: []).others, 1)
    }

    func testAWordPutBackReturnsWhereverItWasChangedTheSameWay() {
        let recording = [["Гасанов", "и", "Гасанов"], ["Гасанов"]], heard = [["Хасанов", nil, nil], ["Хасанов"]]
        let fix = self.fix("Гасанов", to: "Хасанов", in: recording, heard: heard, own: [.init(text: "Хасанов")])
        XCTAssertEqual(fix.texts, [["Хасанов", "и", "Гасанов"], ["Хасанов"]], "The one that was heard as Гасанов is right")
        XCTAssertEqual(fix.places, 2)
    }

    /// The right word has its own capital letter, what was heard has the one it had.
    func testEveryPlacePutBackHasItsOwnCapital() {
        let recording = [["Нужен", "Ксарелто"], ["Ксарелто", "помог"], ["Пил", "Ксарелто"]], heard = [[nil, "ксорелту"], ["Ксорелту", nil], [nil, "ксорелту"]]
        let fix = self.fix("Ксарелто", to: "ксорелту", in: recording, heard: heard, own: [.init(text: "ксорелту"), .init(text: "Ксарелто")])
        XCTAssertEqual(fix.texts, [["Нужен", "ксорелту"], ["Ксорелту", "помог"], ["Пил", "ксорелту"]])
    }

    func testAPlaceThatBeginsOrEndsWithAMarkReturnsEverywhere() {
        for (row, word) in [(" .NET", ".NET"), ("«Ромашка»", "«Ромашка»"), ("Yahoo!", "Yahoo!")] {
            let fix = self.fix(word, to: "рамашка", in: [["на", row, "и"], ["про", row]], heard: [[nil, "рамашка", nil], [nil, "рамашка"]], own: [])
            XCTAssertEqual(fix.texts, [["на", "рамашка", "и"], ["про", "рамашка"]], word)
        }
    }

    /// The place is one word, so a person who writes "0,25" for the 5 of "0,5" types what stands before it as well.
    func testWhatStandsBesideThePlaceIsNotWrittenTwice() {
        let page = String(repeating: "Да. ", count: 5000)
        for (text, shown, written, right) in [
            ("на .net и", "net", ".NET", "на .NET и"), ("по 0,5 мг", "5", "0,25", "по 0,25 мг"), ("по 0,5 мг", "5", "0,75 мг", "по 0,75 мг"), ("Открой yahoo!", "yahoo", "Yahoo!", "Открой Yahoo!"),
            ("завод «ромашка».", "ромашка", "«Ромашка»", "завод «Ромашка»."), ("завод «ромашка и ко»", "ромашка", "«Ромашка»", "завод ««Ромашка» и ко»"),
            // What stood there gets the letters that were typed.
            ("на asp.NET и", "NET", "ASP.NET", "на ASP.NET и"), ("закажи яндекс.такси", "такси", "Яндекс.Такси", "закажи Яндекс.Такси"),
            // Other words do not become parts of what was typed.
            ("да, дальше", "да", "нет, да", "нет, да, дальше"), ("Пока, дом", "дом", "а, потом", "Пока, а, потом"),
            ("очень рад", "рад", "очень рад", "очень очень рад"), ("Да. дом", "дом", page, "Да. " + page),
        ] {
            XCTAssertEqual(self.fix(shown, to: written, in: [[text]], own: []).texts, [[right]])
        }
        let own = [WordDictionaryFile.Word(text: ".NET", heardAs: ["net"])], recording = [["на net и .net"], ["Есть .NET"]]
        for everywhere in [false, true] {
            let fix = self.fix("net", to: ".NET", in: recording, own: own, everywhere: everywhere)
            XCTAssertEqual(fix.texts, [["на .NET и .NET"], ["Есть .NET"]])
            XCTAssertEqual([fix.places, fix.others], [2, 0], "The last one is right already")
        }
    }

    /// A comma, a dose or a first name typed beside the word is meant for this place alone.
    func testOnlyTheWordItselfIsCarriedToOtherPlaces() {
        let recording = [["конечно", "пойдём"], ["ну конечно"]]
        let comma = self.fix("конечно", to: "конечно,", in: recording, own: [])
        XCTAssertEqual(comma.texts, [["конечно,", "пойдём"], ["ну конечно"]])
        XCTAssertEqual([comma.places, comma.others], [1, 0])

        let own = [WordDictionaryFile.Word(text: "Ксарелто", heardAs: ["ксорелто"])]
        let dose = self.fix("ксорелто", to: "Ксарелто 20 мг,", in: [["Пьёт ксорелто"], ["Нет ксорелто 15 мг"]], own: own)
        XCTAssertEqual(dose.texts, [["Пьёт Ксарелто 20 мг,"], ["Нет Ксарелто 15 мг"]])
        XCTAssertEqual([dose.places, dose.others], [2, 0])

        let name = self.fix("Ефремцев", to: "Олег Ефремцев", in: [["Это Ефремцев."], ["Олег Ефремцев и Ефремцев."]], own: [])
        XCTAssertEqual(name.texts, [["Это Олег Ефремцев."], ["Олег Ефремцев и Ефремцев."]])
        XCTAssertEqual(name.others, 0)
        let both = self.fix("печи", to: "Свечи Маннергейма", in: [["Стоит печи."], ["Свечи Маннергейма и печи."]], own: [], everywhere: true)
        XCTAssertEqual(both.texts, [["Стоит Свечи."], ["Свечи Маннергейма и Свечи."]])
    }

    /// A dose that was typed in two places by hand is not taken from the second one.
    func testWhatWasTypedBesideAWordStaysInOtherPlaces() {
        let recording = [["Пьёт Ксарелто 20 мг"], ["Нужен Ксарелто 20 мг"]], heard = [["Пьёт ксорелто"], ["Нужен ксорелто"]]
        for everywhere in [false, true] {
            let fix = self.fix(
                "Ксарелто 20 мг", to: "Ксарелто", in: recording, heard: heard, own: [.init(text: "Ксарелто", heardAs: ["ксорелто"])], everywhere: everywhere
            )
            XCTAssertEqual(fix.texts, [["Пьёт Ксарелто"], ["Нужен Ксарелто 20 мг"]])
            XCTAssertEqual(fix.others, 0)
        }
    }

    /// The dose was typed in one place, and the app wrote the wrong word alone in the others.
    func testASlipBesideADoseIsRepairedInOtherPlaces() {
        let recording = [["Пьёт Кселода 20 мг"], ["Нужен Кселода"], ["Кселода", "помог"]], heard = [["Пьёт ксорелто"], ["Нужен ксорелто"], ["ксорелто", nil]]
        for written in ["Ксарелто 20 мг", "Ксарелто"] {
            let fix = self.fix("Кселода 20 мг", to: written, in: recording, heard: heard, own: [.init(text: "Ксарелто", heardAs: ["ксорелто"])])
            XCTAssertEqual(fix.texts, [["Пьёт \(written)"], ["Нужен Ксарелто"], ["Ксарелто", "помог"]])
            XCTAssertEqual([fix.places, fix.others], [3, 0])
        }
        // An ordinary word may be right there, so these places are only offered, by the word they have.
        let offer = self.fix("Pichu 2", to: "Pichi 2", in: [["Открой Pichu 2"], ["Это Pichu"]], heard: [["Открой печи"], ["Это печи"]], own: [])
        XCTAssertEqual(offer.texts, [["Открой Pichi 2"], ["Это Pichu"]])
        XCTAssertEqual(offer.others, 1)
        XCTAssertEqual(offer.sought, "Pichu")
    }

    /// Nothing shows that a dose would change there as well, so it is not even offered.
    func testAnotherDoseStaysWhereItWasTyped() {
        let recording = [["Утром метфармин 500 мг."], ["Вечером метфармин 500 мг,", "потом метфармин 850 мг, аспирин 500 мг."]]
        let fix = self.fix("метфармин 500", to: "метформин 1000", in: recording, own: [.init(text: "метформин", heardAs: ["метфармин"])])
        XCTAssertEqual(fix.texts, [["Утром метформин 1000 мг."], ["Вечером метформин 500 мг,", "потом метформин 850 мг, аспирин 500 мг."]])
        XCTAssertEqual([fix.places, fix.others], [3, 0])
        let dose = self.fix("500", to: "1000", in: recording, own: [])
        XCTAssertEqual(dose.texts, [["Утром метфармин 1000 мг."], recording[1]])
        XCTAssertEqual([dose.places, dose.others], [1, 0])
    }

    /// The app writes "React" by itself, but not beside an English word.
    func testAWordIsOnlyOfferedInAnEnglishPhrase() {
        let recording = [["Берём react native."], ["Пишем на react.", "How did you react to this?"]]
        let fix = self.fix("react", to: "React", in: recording, own: [.init(text: "React")])
        XCTAssertEqual(fix.texts, [["Берём React native."], ["Пишем на React.", recording[1][1]]])
        XCTAssertEqual([fix.places, fix.others], [2, 1])
        XCTAssertEqual(self.fix("react", to: "React", in: recording, own: [.init(text: "React")], everywhere: true).places, 3)
        // What the app had changed there returns without a question.
        let back = self.fix("IT", to: "it", in: [["Наш IT отдел"], ["Весь IT отдел"]], heard: [["Наш it отдел"], ["Весь it отдел"]], own: [.init(text: "it")])
        XCTAssertEqual(back.texts, [["Наш it отдел"], ["Весь it отдел"]])
    }

    func testOnlyALetterCaseOfOneWordChangesWhereItWasTaught() {
        let recording = [["пил ксарелто и ксарелто"]]
        XCTAssertEqual(self.fix("ксарелто", to: "Ксарелто", in: recording, own: []).texts, [["пил Ксарелто и ксарелто"]])
        XCTAssertEqual(
            self.fix("ксарелто", to: "Ксарелто", in: recording, own: [.init(text: "Ксарелто", heardAs: ["ксарелто"])]).texts,
            [["пил Ксарелто и Ксарелто"]]
        )
    }

    func testTheSamePlacesCanBeFoundLater() throws {
        let paragraphs = [self.words(["Едет"]), self.words(["у печи, печи"])]
        let place = try XCTUnwrap(TranscriptWords.place(like: "Печи", heard: "печи", in: paragraphs))
        XCTAssertEqual(place.paragraph, 1)
        XCTAssertEqual(place.range, paragraphs[1].text.range(of: "печи"))
        XCTAssertNil(TranscriptWords.place(like: "печ", heard: "печ", in: paragraphs))
    }

    func testACapitalOfASentenceIsNotTaught() {
        func spelling(_ written: String, _ recording: [[String]], own: [String] = []) -> String {
            let paragraphs = recording.map { self.words($0) }
            return TranscriptWords.spelling(
                written, at: paragraphs[0].text.startIndex..<paragraphs[0].text.firstIndex(of: " ")!, of: 0, in: paragraphs,
                by: WordDictionaryCorrector(words: own.map { .init(text: $0) })
            )
        }
        XCTAssertEqual(spelling("Дапаглифлозин", [["Допаглифлозин пьёт."], ["Нет допаглифлозина."]]), "дапаглифлозин")
        XCTAssertEqual(spelling("Эфремов", [["Ефремов ждёт."], ["Нет Ефремова."]]), "Эфремов")
        XCTAssertEqual(spelling("Инна", [["Анна пришла."], ["Данная тема."]]), "Инна", "Only the beginning of a word counts")
        XCTAssertEqual(spelling("ЭКГ", [["Екг снято."], ["Нет екг."]]), "ЭКГ")
        XCTAssertEqual(spelling("Pichi", [["Пичи пишет."], ["Открой пичи."]]), "Pichi", "Another alphabet makes it a name")
        // The dictionary knows how its words begin.
        XCTAssertEqual(spelling("Ксарелто", [["Ксарелта помогла."], ["Пил ксарелта."]], own: ["Ксарелто"]), "Ксарелто")
        XCTAssertEqual(spelling("Дапаглифлозин", [["Допаглифлозин пьёт."]], own: ["дапаглифлозин"]), "дапаглифлозин")
    }

    func testRowsThatDoNotMakeTheTextAreLeftAlone() {
        let words = TranscriptWords(text: "другой текст", rows: [.init(id: UUID(), text: "ксарелта", heard: nil)])
        XCTAssertNil(words.edits([.init(range: words.text.startIndex..<words.text.endIndex, text: "Ксарелто")]))
        XCTAssertNil(TranscriptWords.fix(
            words.text.startIndex..<words.text.endIndex,
            of: 0,
            to: "Ксарелто",
            in: [words],
            by: WordDictionaryCorrector(words: []),
            isRussian: true
        ))
    }

    // MARK: - Support

    /// The rows and the text the screen makes of them.
    private func words(_ rows: [String], heard: [String?] = []) -> TranscriptWords {
        let rows = rows.enumerated().map { TranscriptWords.Row(id: UUID(), text: $1, heard: heard.isEmpty ? nil : heard[$0]) }
        var text = "", previous: String?
        for row in rows {
            let isEmptied = row.text.isEmpty && row.heard != nil
            if !isEmptied { text += MeetingTranscriptExporter.DisplayParagraph.separator(after: previous, before: row.text) + row.text }
            previous = isEmptied ? text : row.text
        }
        return TranscriptWords(text: text, rows: rows)
    }

    private func range(_ part: String, in words: TranscriptWords) -> Range<String.Index> { words.text.range(of: part)! }

    private func word(in words: TranscriptWords, at part: String) -> String? {
        words.word(at: self.range(part, in: words).lowerBound).map { String(words.text[$0]) }
    }

    private func changes(_ rows: [String], heard: [String?]) -> [String] {
        let words = self.words(rows, heard: heard)
        return words.changes.map { "\(words.text[$0.range]) < \($0.heard)" }
    }

    private func fix(
        _ shown: String, to written: String, in recording: [[String]], heard: [[String?]]? = nil,
        own: [WordDictionaryFile.Word], everywhere: Bool = false
    ) -> (texts: [[String]], places: Int, others: Int, sought: String) {
        let paragraphs = recording.enumerated().map { self.words($1, heard: heard?[$0] ?? []) }
        guard let fix = TranscriptWords.fix(
            self.range(shown, in: paragraphs[0]),
            of: 0,
            to: written,
            in: paragraphs,
            by: WordDictionaryCorrector(words: own),
            isRussian: true,
            everywhere: everywhere
        ) else { return ([], 0, 0, "") }
        let edits = Dictionary(uniqueKeysWithValues: fix.edits.map { ($0.segmentID, $0.text) })
        return (paragraphs.map { $0.rows.map { edits[$0.id] ?? $0.text } }, fix.places, fix.others, fix.sought)
    }
}
