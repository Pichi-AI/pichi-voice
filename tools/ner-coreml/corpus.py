"""Deterministic synthetic Russian corpus for NER parity tests.

All names, numbers, e-mail addresses and addresses are generated from templates and random
digits with a fixed seed. No real personal data is used. E-mail domains are reserved
(example.org, *.invalid). Phone and card numbers are random digits.

Usage: python corpus.py [--out corpus.jsonl] [--seed N]
"""
from __future__ import annotations

import argparse
import json
import random
from pathlib import Path

SEED = 20261202

# (nominative, genitive, dative, instrumental)
MALE_FIRST = [("Иван", "Ивана", "Ивану", "Иваном"), ("Пётр", "Петра", "Петру", "Петром"),
              ("Алексей", "Алексея", "Алексею", "Алексеем"), ("Дмитрий", "Дмитрия", "Дмитрию", "Дмитрием"),
              ("Сергей", "Сергея", "Сергею", "Сергеем"), ("Андрей", "Андрея", "Андрею", "Андреем"),
              ("Михаил", "Михаила", "Михаилу", "Михаилом"), ("Николай", "Николая", "Николаю", "Николаем"),
              ("Владимир", "Владимира", "Владимиру", "Владимиром"), ("Олег", "Олега", "Олегу", "Олегом"),
              ("Артём", "Артёма", "Артёму", "Артёмом"), ("Максим", "Максима", "Максиму", "Максимом")]
FEMALE_FIRST = [("Анна", "Анны", "Анне", "Анной"), ("Мария", "Марии", "Марии", "Марией"),
                ("Елена", "Елены", "Елене", "Еленой"), ("Ольга", "Ольги", "Ольге", "Ольгой"),
                ("Наталья", "Натальи", "Наталье", "Натальей"), ("Татьяна", "Татьяны", "Татьяне", "Татьяной"),
                ("Ирина", "Ирины", "Ирине", "Ириной"), ("Светлана", "Светланы", "Светлане", "Светланой"),
                ("Екатерина", "Екатерины", "Екатерине", "Екатериной"), ("Юлия", "Юлии", "Юлии", "Юлией")]
MALE_PATR = [("Иванович", "Ивановича", "Ивановичу", "Ивановичем"), ("Петрович", "Петровича", "Петровичу", "Петровичем"),
             ("Сергеевич", "Сергеевича", "Сергеевичу", "Сергеевичем"), ("Андреевич", "Андреевича", "Андреевичу", "Андреевичем"),
             ("Алексеевич", "Алексеевича", "Алексеевичу", "Алексеевичем"), ("Николаевич", "Николаевича", "Николаевичу", "Николаевичем")]
FEMALE_PATR = [("Ивановна", "Ивановны", "Ивановне", "Ивановной"), ("Петровна", "Петровны", "Петровне", "Петровной"),
               ("Сергеевна", "Сергеевны", "Сергеевне", "Сергеевной"), ("Андреевна", "Андреевны", "Андреевне", "Андреевной"),
               ("Алексеевна", "Алексеевны", "Алексеевне", "Алексеевной"), ("Николаевна", "Николаевны", "Николаевне", "Николаевной")]
SURNAME_STEMS = ["Смирн", "Кузнец", "Попов", "Васильев", "Соколов", "Михайлов", "Новиков", "Фёдоров", "Морозов",
                 "Волков", "Алексеев", "Лебедев", "Семёнов", "Егоров", "Павлов", "Козлов", "Степанов", "Николаев",
                 "Орлов", "Андреев", "Макаров", "Никитин", "Захаров", "Зайцев", "Соловьёв", "Борисов", "Яковлев"]
ORGS = ["ООО «Ромашка»", "АО «Вектор»", "ПАО «Север»", "ООО «Техносервис»", "ИП Кузнецов", "Сбербанк", "Яндекс",
        "АО «Тинькофф Банк»", "ООО «Альфа Логистик»", "ПАО «Газпром»", "ЗАО «Прогресс»", "ООО «Лунный свет»"]
CITIES = ["Москва", "Санкт-Петербург", "Новосибирск", "Екатеринбург", "Казань", "Нижний Новгород", "Самара",
          "Омск", "Челябинск", "Ростов-на-Дону", "Уфа", "Красноярск", "Пермь", "Воронеж", "Волгоград"]
STREETS = ["ул. Ленина", "ул. Советская", "проспект Мира", "ул. Гагарина", "ул. Пушкина", "Невский проспект",
           "ул. Садовая", "ул. Молодёжная", "пер. Школьный", "бульвар Победы", "ул. Центральная", "ул. Кирова"]
MONTHS = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября",
          "ноября", "декабря"]
DOMAINS = ["example.org", "mail.invalid", "post.invalid", "firma.invalid", "example.com"]
LATIN = {"а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh", "з": "z", "и": "i",
         "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t",
         "у": "u", "ф": "f", "х": "h", "ц": "c", "ч": "ch", "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "",
         "э": "e", "ю": "yu", "я": "ya"}


def translit(s: str) -> str:
    return "".join(LATIN.get(c, c) for c in s.lower())


class Builder:
    """Builds text from literal segments and typed PII values, tracking gold character offsets."""

    def __init__(self):
        self.text = ""
        self.gold: list[list] = []  # [start, end, kind] in Unicode code points

    def lit(self, s: str):
        self.text += s
        return self

    def val(self, s: str, kind: str):
        start = len(self.text)
        self.text += s
        self.gold.append([start, len(self.text), kind])
        return self


class Gen:
    def __init__(self, seed: int):
        self.r = random.Random(seed)

    def digits(self, n: int) -> str:
        return "".join(str(self.r.randrange(10)) for _ in range(n))

    def person(self, case: int = 0, parts: int = 3):
        """Returns (text, gender). case: 0 nom, 1 gen, 2 dat, 3 instr. parts: 1 surname, 2 first+surname, 3 full."""
        male = self.r.random() < 0.55
        first = self.r.choice(MALE_FIRST if male else FEMALE_FIRST)[case]
        patr = self.r.choice(MALE_PATR if male else FEMALE_PATR)[case]
        stem = self.r.choice(SURNAME_STEMS)
        if stem == "Смирн":
            sur = {True: ["Смирнов", "Смирнова", "Смирнову", "Смирновым"],
                   False: ["Смирнова", "Смирновой", "Смирновой", "Смирновой"]}[male][case]
        elif stem == "Кузнец":
            sur = {True: ["Кузнецов", "Кузнецова", "Кузнецову", "Кузнецовым"],
                   False: ["Кузнецова", "Кузнецовой", "Кузнецовой", "Кузнецовой"]}[male][case]
        elif stem in ("Никитин",):
            sur = {True: ["Никитин", "Никитина", "Никитину", "Никитиным"],
                   False: ["Никитина", "Никитиной", "Никитиной", "Никитиной"]}[male][case]
        else:
            sur = {True: [stem, stem + "а", stem + "у", stem + "ым"],
                   False: [stem + "а", stem + "ой", stem + "ой", stem + "ой"]}[male][case]
        if parts == 1:
            return sur, male
        if parts == 2:
            return f"{first} {sur}", male
        return f"{sur} {first} {patr}", male

    def phone(self) -> str:
        a, b, c, d = "9" + self.digits(2), self.digits(3), self.digits(2), self.digits(2)
        return self.r.choice([f"+7 ({a}) {b}-{c}-{d}", f"8 {a} {b} {c} {d}", f"+7{a}{b}{c}{d}",
                              f"8-{a}-{b}-{c}-{d}", f"+7 {a} {b}-{c}-{d}"])

    def email(self, person_text: str | None = None) -> str:
        base = translit(person_text.split()[0]) if person_text else "user" + self.digits(2)
        first = translit(person_text.split()[1])[:1] if person_text and len(person_text.split()) > 1 else ""
        login = self.r.choice([base, f"{first}.{base}" if first else base, f"{base}{self.digits(2)}", f"{base}_{self.digits(3)}"])
        return f"{login}@{self.r.choice(DOMAINS)}"

    def address(self) -> str:
        city, street = self.r.choice(CITIES), self.r.choice(STREETS)
        house, flat = self.r.randrange(1, 140), self.r.randrange(1, 300)
        return self.r.choice([f"г. {city}, {street}, д. {house}, кв. {flat}",
                              f"{city}, {street}, дом {house}, квартира {flat}",
                              f"{self.digits(6)}, г. {city}, {street}, {house}-{flat}",
                              f"{city}, {street} {house}, офис {flat}"])

    def date(self) -> str:
        d, m, y = self.r.randrange(1, 29), self.r.randrange(1, 13), self.r.randrange(1955, 2006)
        return self.r.choice([f"{d} {MONTHS[m - 1]} {y} года", f"{d:02d}.{m:02d}.{y}", f"{d:02d}/{m:02d}/{y}"])

    def passport(self) -> str:
        s, n = self.digits(4), self.digits(6)
        return self.r.choice([f"{s[:2]} {s[2:]} {n}", f"{s} {n}", f"{s[:2]} {s[2:]} № {n}"])

    def card(self) -> str:
        g = [self.digits(4) for _ in range(4)]
        return self.r.choice([" ".join(g), "-".join(g), "".join(g)])

    def inn(self) -> str:
        return self.digits(12)

    def snils(self) -> str:
        return f"{self.digits(3)}-{self.digits(3)}-{self.digits(3)} {self.digits(2)}"

    def org(self) -> str:
        return self.r.choice(ORGS)


def pii_sentence(g: Gen, i: int) -> Builder:
    b = Builder()
    r = g.r
    kind = i % 20
    if kind == 0:
        name, _ = g.person(0, 3)
        b.lit("Клиент ").val(name, "PER").lit(" обратился в службу поддержки по вопросу возврата.")
    elif kind == 1:
        name, _ = g.person(0, 2)
        b.lit("Позвоните ").val(name, "PER").lit(" по номеру ").val(g.phone(), "PHONE").lit(", он на связи до шести вечера.")
    elif kind == 2:
        name, _ = g.person(0, 2)
        b.lit("Напишите на ").val(g.email(name), "EMAIL").lit(" и укажите номер заказа.")
    elif kind == 3:
        name, _ = g.person(2, 3)
        b.lit("Передайте документы ").val(name, "PER").lit(" в понедельник до обеда.")
    elif kind == 4:
        name, _ = g.person(0, 3)
        b.lit("Доставка для ").val(name, "PER").lit(" по адресу: ").val(g.address(), "ADDRESS").lit(".")
    elif kind == 5:
        name, _ = g.person(0, 3)
        b.lit("Паспорт гражданина ").val(name, "PER").lit(", серия и номер ").val(g.passport(), "PASSPORT").lit(".")
    elif kind == 6:
        name, male = g.person(0, 2)
        b.val(name, "PER").lit(" родился " if male else " родилась ").val(g.date(), "DOB").lit(" в городе ").lit(r.choice(CITIES)).lit(".")
    elif kind == 7:
        b.lit("Оплата картой ").val(g.card(), "CARD").lit(", срок действия до конца года.")
    elif kind == 8:
        name, _ = g.person(1, 3)
        b.lit("Заявление ").val(name, "PER").lit(" рассмотрено, ответ отправлен на ").val(g.email(), "EMAIL").lit(".")
    elif kind == 9:
        name, _ = g.person(0, 2)
        b.lit("Менеджер ").val(g.org(), "ORG").lit(" ").val(name, "PER").lit(" подтвердил встречу на завтра.")
    elif kind == 10:
        b.lit("Мой телефон ").val(g.phone(), "PHONE").lit(", запишите, пожалуйста.")
    elif kind == 11:
        name, _ = g.person(3, 2)
        b.lit("Договор подписан с ").val(name, "PER").lit(", ИНН ").val(g.inn(), "INN").lit(".")
    elif kind == 12:
        b.lit("Адрес регистрации: ").val(g.address(), "ADDRESS").lit(", телефон ").val(g.phone(), "PHONE").lit(".")
    elif kind == 13:
        name, _ = g.person(0, 3)
        b.lit("ФИО: ").val(name, "PER").lit(". Дата рождения: ").val(g.date(), "DOB").lit(".")
    elif kind == 14:
        b.lit("Компания ").val(g.org(), "ORG").lit(" открыла новый офис в городе ").lit(r.choice(CITIES)).lit(".")
    elif kind == 15:
        name, _ = g.person(0, 2)
        b.lit("Скажите, это ").val(name, "PER").lit("? Мне дали ваш номер ").val(g.phone(), "PHONE").lit(".")
    elif kind == 16:
        b.lit("СНИЛС ").val(g.snils(), "SNILS").lit(" и паспорт ").val(g.passport(), "PASSPORT").lit(" приложены к анкете.")
    elif kind == 17:
        name, _ = g.person(0, 1)
        b.lit("Господин ").val(name, "PER").lit(" просил перенести звонок на четверг.")
    elif kind == 18:
        name, _ = g.person(0, 3)
        b.lit("Держатель карты ").val(name, "PER").lit(", номер ").val(g.card(), "CARD").lit(", CVV ").lit(g.digits(3)).lit(".")
    else:
        name, _ = g.person(0, 2)
        b.lit("Встреча с ").val(name, "PER").lit(" из ").val(g.org(), "ORG").lit(" состоится в офисе по адресу ").val(g.address(), "ADDRESS").lit(".")
    return b


NO_PII = [
    "Погода в выходные будет тёплой, возможны небольшие дожди ближе к вечеру.",
    "Нужно обновить презентацию и отправить её команде до конца недели.",
    "Стоимость подписки составила двенадцать тысяч пятьсот рублей за год.",
    "Совещание начнётся в пятнадцать тридцать в большой переговорной на третьем этаже.",
    "Пожалуйста, проверьте, что все файлы сохранены в общей папке проекта.",
    "Мы обсудили план релиза и решили сдвинуть тестирование на следующий спринт.",
    "Поезд отправляется с третьего пути, посадка начнётся за двадцать минут.",
    "Рецепт простой: мука, яйца, молоко и щепотка соли, перемешать до однородности.",
    "Заказ собран и передан в службу доставки, трекинг-номер появится в личном кабинете.",
    "Исследование показало, что регулярные прогулки улучшают сон и настроение.",
    "На следующей неделе планируется обновление приложения с исправлением ошибок.",
    "Температура в серверной должна оставаться в пределах допустимых значений.",
    "Мне нужен отчёт по продажам за прошлый квартал в формате таблицы.",
    "Курс обучения включает десять занятий и итоговый проект.",
    "Спасибо, всё получилось, можно закрывать задачу.",
    "Давайте созвонимся завтра и разберём все открытые вопросы по проекту.",
    "Стоимость доставки зависит от веса посылки и расстояния.",
    "Библиотека работает с девяти утра до восьми вечера, кроме воскресенья.",
    "Результаты тестирования показали рост скорости на двадцать процентов.",
    "Он сказал, что вернётся через час, и попросил не отключать свет.",
]


def long_document(g: Gen, n: int) -> Builder:
    """Many sentences glued together to exceed one 256-token window and exercise stride/overlap."""
    b = Builder()
    for k in range(n):
        s = pii_sentence(g, g.r.randrange(1000)) if k % 3 != 2 else None
        if s is None:
            b.lit(g.r.choice(NO_PII))
        else:
            shift = len(b.text)
            b.text += s.text
            b.gold += [[a + shift, e + shift, kd] for a, e, kd in s.gold]
        b.lit(" ")
    return b


def generate(seed: int = SEED, n_pii: int = 340, n_clean: int = 80, n_long: int = 12) -> list[dict]:
    g = Gen(seed)
    items: list[dict] = []
    for i in range(n_pii):
        b = pii_sentence(g, i)
        items.append({"id": f"pii-{i:03d}", "text": b.text, "gold": b.gold})
    for i in range(n_clean):
        items.append({"id": f"clean-{i:03d}", "text": NO_PII[i % len(NO_PII)] if i < len(NO_PII) else
                      g.r.choice(NO_PII) + " " + g.r.choice(NO_PII), "gold": []})
    for i in range(n_long):
        b = long_document(g, 30 + 6 * i)
        items.append({"id": f"long-{i:02d}", "text": b.text.strip(), "gold": b.gold})
    return items


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="corpus.jsonl")
    ap.add_argument("--seed", type=int, default=SEED)
    a = ap.parse_args()
    data = generate(a.seed)
    Path(a.out).write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in data) + "\n", encoding="utf-8")
    print(f"{len(data)} items, {sum(len(x['gold']) for x in data)} gold values -> {a.out}")
