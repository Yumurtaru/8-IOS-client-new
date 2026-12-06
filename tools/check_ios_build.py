#!/usr/bin/env python3
"""
Проверки того, что уже роняло сборку в Codemagic (компилятора Swift здесь нет):
  1. API новее цели развёртывания (iOS 16.0 по project.yml).
  2. Метки аргументов, которых у вызываемого типа нет ВООБЩЕ.
  3. ПРОБЕЛЫ: пробел только с одной стороны «=», «==», «&&»… (`let a =f()`).
  4. СКОРОСТЬ: длинная склейка строк «+» внутри Text(…) — Xcode 26 не успевает
     проверить типы. Склеивать интерполяцией.
  6. ASYNC: UIApplication.shared.open(url) без await в Task/async — completionHandler-вариант.
  7. СКОРОСТЬ: Task { if let … = await … } прямо в Button — вынести в private func.
  8. ПОДПИСЬ: у типа есть ЯВНЫЙ init, а вызов передаёт метку, которой ни в одном
     init нет (свойство с дефолтом есть — memberwise при явном init не создаётся).
  9. СТРОКА: «\\(» вне строкового литерала — интерполяция после закрытой кавычки.
 11. ИМПОРТ: NSLock/Date/URL… без import Foundation (Network/Combine его не дают в Xcode 26).
 13. ЛИТЕРАЛ: незакрытая строка "…" на строке (настоящий перевод строки внутри литерала).
 12. АТРИБУТ: attr[r].underlineStyle = … — неоднозначно (SwiftUI/UIKit); писать AttributeScopes.SwiftUIAttributes.….self.
Запуск: из папки проекта `T=Sources py -3 tools/check_ios_build.py`
(админке и курьеру — тот же файл из 8 IOS-client-new/tools).

Правило 2 намеренно узкое: не «не передан обязательный аргумент» (там куча
ложных срабатываний из-за @State/@Environment и memberwise-init), а «такого
имени в объявлении типа нет ни разу» — ровно случай FavoritesScreen.
"""
import re, sys, glob, os

files = sorted(glob.glob(os.environ.get('T','tree') + '/**/*.swift', recursive=True))
src = {f: open(f, encoding='utf-8').read() for f in files}
out = []
def add(kind, f, line, msg): out.append((kind, f.replace(os.environ.get('T','tree') + '/', ''), line, msg))

# ── 1) Доступность ───────────────────────────────────────────────────────────
NEWER = {
    'ContentUnavailableView': 'iOS 17', 'scrollTargetBehavior': 'iOS 17',
    'scrollTargetLayout': 'iOS 17', 'containerRelativeFrame': 'iOS 17',
    'symbolEffect': 'iOS 17', 'sensoryFeedback': 'iOS 17',
    'PhaseAnimator': 'iOS 17', 'KeyframeAnimator': 'iOS 17',
    'contentMargins': 'iOS 17', 'scrollPosition': 'iOS 17',
    'visualEffect': 'iOS 17', 'toolbarTitleDisplayMode': 'iOS 17',
    'scrollBounceBehavior': 'iOS 16.4', 'onScrollGeometryChange': 'iOS 18',
    'MeshGradient': 'iOS 18', 'onScrollVisibilityChange': 'iOS 18',
    'tabViewBottomAccessory': 'iOS 26', 'glassEffect': 'iOS 26',
}
for f, text in src.items():
    for i, ln in enumerate(text.split('\n'), 1):
        if '@available' in ln or '#available' in ln: continue
        for api, ver in NEWER.items():
            if re.search(r'[.(\s]' + re.escape(api) + r'\b', ln):
                add('ДОСТУПНОСТЬ', f, i, f'{api} — {ver}, а цель сборки iOS 16.0')
        if re.search(r'@Observable\b', ln):
            add('ДОСТУПНОСТЬ', f, i, '@Observable — iOS 17, а цель сборки iOS 16.0')

# onChange: на iOS 16 ровно один параметр в замыкании
for f, text in src.items():
    for m in re.finditer(r'\.onChange\(of:\s*[^)]+\)\s*\{\s*([^}\n]*?)\s+in', text):
        if ',' in m.group(1):
            add('ДОСТУПНОСТЬ', f, text[:m.start()].count('\n') + 1,
                'onChange с двумя параметрами — iOS 17; на iOS 16 нужен один')

# ── 2) Метки, которых у типа нет ─────────────────────────────────────────────
# Тело каждого объявленного типа — чтобы искать в нём имя метки.
bodies = {}
def type_bodies(text):
    """Тела всех объявленных типов — по балансу скобок, а не по отступу:
    однострочные объявления (struct X { let a: Int }) иначе «съедали» весь
    остаток файла и давали горы ложных срабатываний."""
    res = []
    for m in re.finditer(r'(?:^|\n)\s*(?:public |private |fileprivate |internal |final )*'
                         r'(?:struct|class|enum)\s+(\w+)', text):
        name = m.group(1)
        i = text.find('{', m.end())
        if i < 0: continue
        depth, j = 0, i
        while j < len(text):
            if text[j] == '{': depth += 1
            elif text[j] == '}':
                depth -= 1
                if depth == 0: break
            j += 1
        res.append((name, text[i + 1:j]))
    return res

for f, text in src.items():
    for name, body in type_bodies(text):
        if name in bodies:
            bodies[name]['text'] += '\n' + body      # extension дополняет тип
        else:
            bodies[name] = {'text': body, 'file': f}

for f, text in src.items():
    for m in re.finditer(r'\b([A-Z]\w+)\(([^()]*(?:\([^()]*\)[^()]*)*)\)', text):
        name, args = m.group(1), m.group(2)
        if name not in bodies: continue
        body = bodies[name]['text']
        # Вырезаем вложенные вызовы: иначе метки ЧУЖИХ функций
        # (OrderFlow.stepTitle(key, shopType:)) приписывались бы внешнему типу.
        flat, depth = [], 0
        for ch in args:
            if ch == '(': depth += 1
            elif ch == ')': depth -= 1
            elif depth == 0: flat.append(ch)
        args_top = ''.join(flat)
        for lm in re.finditer(r'(?:^|,)\s*(\w+)\s*:', args_top):
            label = lm.group(1)
            if not re.search(r'\b' + re.escape(label) + r'\b', body):
                add('ПОДПИСЬ', f, text[:m.start()].count('\n') + 1,
                    f'{name}(…): метки «{label}» в объявлении нет '
                    f'({os.path.basename(bodies[name]["file"])})')

# ── 3) и 4): по коду без строк и комментариев ───────────────────────────────
def code_only(text):
    """Та же длина и те же переводы строк; содержимое строковых литералов —
    'x' (кавычки остаются), комментарии — пробелы. Интерполяция \\( … ) — тоже 'x'."""
    o, i, n = list(text), 0, len(text)
    def blank(a, b, ch):
        for k in range(a, b):
            if o[k] != '\n': o[k] = ch
    def skip_str(j, hashes, multi):
        """j — первый знак после открывающей кавычки; вернуть индекс после закрывающей."""
        close = ('"""' if multi else '"') + '#' * hashes
        while j < n:
            c = text[j]
            if c == '\n' and not multi and hashes == 0: return j
            if c == '\\' and text[j + 1:j + 1 + hashes] == '#' * hashes:
                k = j + 1 + hashes
                if k < n and text[k] == '(':          # интерполяция
                    depth, k = 1, k + 1
                    while k < n and depth:
                        if text[k] == '(': depth += 1
                        elif text[k] == ')': depth -= 1
                        elif text[k] == '"': k = skip_str(k + 1, 0, False) - 1
                        k += 1
                    j = k; continue
                j = k + 1; continue
            if text.startswith(close, j): return j + len(close)
            j += 1
        return n
    while i < n:
        c = text[i]
        if text.startswith('//', i):
            e = text.find('\n', i); e = n if e < 0 else e
            blank(i, e, ' '); i = e; continue
        if text.startswith('/*', i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith('/*', j): depth += 1; j += 2
                elif text.startswith('*/', j): depth -= 1; j += 2
                else: j += 1
            blank(i, j, ' '); i = j; continue
        m = re.match(r'(#*)("""|")', text[i:i + 12])
        if m and (m.group(1) == '' or text[i:i + len(m.group(0))] == m.group(0)) and (c == '"' or c == '#'):
            h, q = len(m.group(1)), m.group(2)
            s = i + h + len(q)
            e = skip_str(s, h, q == '"""')
            end_q = len(q) + h
            blank(s, max(s, e - end_q), 'x'); i = e; continue
        i += 1
    return ''.join(o)

code = {f: code_only(t) for f, t in src.items()}

# 3) «'=' must have consistent whitespace on both sides» — пробел только с одной
#    стороны инфиксного оператора (AssistantModels.swift: `let help =rx(…)`).
OPS = r'(?:==|!=|\+=|-=|\*=|/=|&&|\|\||\?\?|=)'
for f, text in code.items():
    for i, ln in enumerate(text.split('\n'), 1):
        for m in re.finditer(r'(?<=[ \t])' + OPS + r'(?=[^\s=&|?>])', ln):
            add('ПРОБЕЛЫ', f, i, f'«{m.group(0)}»: пробел слева есть, справа нет')
        for m in re.finditer(r'(?<=[\w)\]"])' + OPS + r'(?=[ \t])', ln):
            add('ПРОБЕЛЫ', f, i, f'«{m.group(0)}»: пробел справа есть, слева нет')

# 4) Длинная склейка строк через «+» в одном выражении: Xcode 26 не успевает
#    вывести типы («unable to type-check this expression in reasonable time»,
#    AppsNotifyView.swift). Склеивать интерполяцией "\(a) / \(b)".
for f, text in code.items():
    lines = text.split('\n')
    i = 0
    while i < len(lines):
        start, stmt = i, lines[i]
        while i + 1 < len(lines) and re.match(r'\s*\+', lines[i + 1]):
            i += 1; stmt += ' ' + lines[i]
        pluses = len(re.findall(r'(?<![+=])\+(?![+=])', stmt))
        # Медленно именно внутри Text(…): у Text много init (String,
        # LocalizedStringKey, AttributedString…), перебор растёт экспоненциально.
        # Такие же цепочки вне Text Xcode 26 собирает (сборки проходили), внутри
        # Text — до 6 частей собирал (продавец, админка), на 9 частях упал.
        # Text(…) + Text(…) — другое (склейка Text), его не считаем.
        if pluses >= 6 and '"' in stmt and re.search(r'\bText\(', stmt) \
                and not re.search(r'\+\s*Text\(', stmt):
            add('СКОРОСТЬ', f, start + 1, f'склейка строк из {pluses + 1} частей через «+» — заменить интерполяцией')
        i += 1

# 5) Свойства, изолированные главным потоком (@MainActor), из неизолированного
#    контекста: Xcode 26 — ошибка «main actor-isolated class property … can not be
#    referenced from a nonisolated context» (BarcodeScannerView.swift, сборка 5
#    покупателя). Список — только API, на которых сборка реально падала.
MAIN_ACTOR_API = re.compile(r'\bDataScannerViewController\.(?:isSupported|isAvailable)\b')
MAIN_ACTOR_TYPE = re.compile(r'\b(?:struct|class)\s+\w+\s*:[^{]*\b(?:View|App|UIViewController|UIViewControllerRepresentable)\b')
ANY_TYPE = re.compile(r'\b(?:enum|struct|class|extension|actor)\s+\w+')
for f, text in code.items():
    lines = text.split('\n')
    for i, ln in enumerate(lines):
        if not MAIN_ACTOR_API.search(ln):
            continue
        ind = len(ln) - len(ln.lstrip())
        ok = False
        for j in range(i - 1, -1, -1):
            prev = lines[j]
            pind = len(prev) - len(prev.lstrip())
            if not prev.strip() or pind >= ind:
                continue
            ind = pind
            here = prev + ' ' + (lines[j - 1] if j else '')
            if '@MainActor' in here or MAIN_ACTOR_TYPE.search(prev):
                ok = True
                break
            if ANY_TYPE.search(prev):
                break
        if not ok:
            add('ПОТОК', f, i + 1, 'DataScannerViewController.isSupported/isAvailable — только в @MainActor (пометить член или тип)')

# 6) UIApplication.shared.open(url) с ОДНИМ аргументом в async-контексте (Task { … }, async func):
#    Xcode 26 выбирает async-перегрузку и требует await — «expression is 'async' but is not marked
#    with 'await'» (NotifyTelegramSection.swift, сборка покупателя 17.11.2026). Правильно:
#    UIApplication.shared.open(url, options: [:], completionHandler: nil) — синхронно и с iOS 10.
OPEN1 = re.compile(r'UIApplication\.shared\.open\(\s*[^,()]+(\([^()]*\))?\s*\)')
TASK_OPEN = re.compile(r'\bTask\s*(\.detached)?\s*(\(|\{)')
for f, text in code.items():
    lines = text.split('\n')
    for i, ln in enumerate(lines):
        m = OPEN1.search(ln)
        if not m:
            continue
        before = ln[:m.start()]
        is_async = False
        start = i - 1
        if TASK_OPEN.search(before):
            is_async, start = True, -1
        elif re.search(r'\bButton\s*(\(|\{)|\.onTapGesture|\bfunc\b', before):
            start = -1
        for k in range(start, max(-1, i - 40), -1):
            x = lines[k]
            if TASK_OPEN.search(x):
                is_async = True; break
            if re.search(r'\bfunc\b', x):
                is_async = 'async' in x; break
            if re.search(r'\bButton\s*(\(|\{)|\.onTapGesture|\.onReceive|\bDispatchQueue\b', x):
                break
        if is_async:
            add('ASYNC', f, i + 1, 'open(url) в async-контексте — open(url, options: [:], completionHandler: nil)')

# 7) Task { if let x = await … { состояние = … } } прямо в замыкании Button внутри большого body:
#    «the compiler is unable to type-check this expression in reasonable time» (DocumentsView.swift,
#    сборка продавца 17.11.2026). Правильно: вынести в private func вью (Task { @MainActor in … } там).
INLINE_TASK = re.compile(r'\bTask\s*(\{|@MainActor\s+in)?[^}\n]*\{\s*if\s+let\s+\w+\s*=\s*await\b')
for f, text in code.items():
    lines = text.split('\n')
    for i, ln in enumerate(lines):
        if INLINE_TASK.search(ln) and any(re.search(r'\bButton\b', x) for x in lines[max(0, i - 2):i + 1]):
            add('СКОРОСТЬ', f, i + 1, 'Task { if let … = await … } в Button — вынести в private func (Xcode 26 не успевает)')

# 8) Явный init без метки, которую передаёт вызов: «extra argument 'onStale' in call»
#    (RegistrationDetailView.swift, админка, Codemagic №24, 30.11.2026). Правило 2 не ловит:
#    имя есть в теле как свойство (var onStale = …), но при ЯВНОМ init memberwise не создаётся.
def top_inits(body):
    """Списки параметров init, объявленных на верхнем уровне тела типа."""
    res, depth, i, n = [], 0, 0, len(body)
    while i < n:
        c = body[i]
        if c == '{': depth += 1
        elif c == '}': depth -= 1
        elif depth == 0:
            m = re.match(r'\binit[?!]?\s*(<[^>]*>)?\s*\(', body[i:i + 80])
            if m and (i == 0 or not (body[i - 1].isalnum() or body[i - 1] in '_.')):
                j, d = i + m.end(), 1
                k = j
                while k < n and d:
                    if body[k] == '(': d += 1
                    elif body[k] == ')': d -= 1
                    k += 1
                res.append(body[j:k - 1]); i = k; continue
        i += 1
    return res

def init_labels(params):
    labels, depth, cur = set(), 0, ''
    params = params.replace('->', '  ')          # стрелка типа замыкания — не скобка
    for ch in params + ',':
        if ch in '([<': depth += 1
        elif ch in ')]>': depth -= 1
        if ch == ',' and depth == 0:
            mm = re.match(r'\s*(?:@\w+\s+)*(\w+)(?:\s+\w+)?\s*:', cur)
            if mm: labels.add(mm.group(1))
            cur = ''
        else:
            cur += ch
    return labels

decl_count = {}
for f, text in src.items():
    for name, _ in type_bodies(text):
        decl_count[name] = decl_count.get(name, 0) + 1
explicit = {}
for name, info in bodies.items():
    if decl_count.get(name, 0) != 1: continue     # одноимённые вложенные типы (Coordinator) — не различить
    inits = top_inits(code_only(info['text']))
    if inits:
        explicit[name] = set().union(*[init_labels(p) for p in inits])
for f, text in code.items():
    raw = src[f]
    for m in re.finditer(r'(?<![\w.])([A-Z]\w+)\(', raw):
        name = m.group(1)
        if name not in explicit or code[f][m.start()] == 'x': continue
        j, d = m.end(), 1
        while j < len(raw) and d:
            if raw[j] == '(': d += 1
            elif raw[j] == ')': d -= 1
            j += 1
        args = raw[m.end():j - 1]
        flat, depth = [], 0
        for ch in args:
            if ch in '([{': depth += 1
            elif ch in ')]}': depth -= 1
            elif depth == 0: flat.append(ch)
        for lm in re.finditer(r'(?:^|,)\s*(\w+)\s*:(?!:)', ''.join(flat)):
            label = lm.group(1)
            if label not in explicit[name]:
                add('ПОДПИСЬ', f, raw[:m.start()].count('\n') + 1,
                    f'{name}(…): метки «{label}» нет ни в одном явном init '
                    f'({os.path.basename(bodies[name]["file"])}) — дописать параметр в init')

# 9) «\(» вне строки: правка заменила склейку на интерполяцию и оставила закрывающую
#    кавычку перед \( (PoolCallViews.swift продавца, 30.11.2026). В коде вне строк «\(»
#    не бывает (key path — это «\.» или «\Тип»).
for f, text in code.items():
    for i, ln in enumerate(text.split('\n'), 1):
        if '\\(' in ln:
            add('СТРОКА', f, i, '«\\(» вне строки — лишняя кавычка перед интерполяцией')

# 10) .frame(width:/height: …) вместе с min/max/ideal — «extra argument 'minHeight' in call»
#     (ProductView.swift покупателя, Codemagic №9, 30.11.2026): это два разных frame — разнести.
FRAME_MIX = re.compile(r'\.frame\(\s*(?:width|height)\s*:[^()]*(?:\([^()]*\)[^()]*)*\b(?:min|max|ideal)(?:Width|Height)\s*:')
for f, text in code.items():
    for i, ln in enumerate(text.split('\n'), 1):
        if FRAME_MIX.search(ln):
            add('ПОДПИСЬ', f, i, '.frame(width/height:) смешан с min/max — разнести на два .frame(…)')

# 11) ИМПОРТ: типы Foundation (NSLock, Date, URL, UserDefaults…) в файле без import Foundation/SwiftUI/UIKit.
#     Xcode 26 не даёт их через Network/Combine — «cannot find 'NSLock' in scope»
#     (NetworkMonitor.swift покупателя, Codemagic №21, 02.12.2026).
FOUNDATION_T = re.compile(r'\b(NSLock|NSRecursiveLock|Date|URL|URLSession|URLRequest|Data|JSONDecoder|JSONEncoder|'
                          r'JSONSerialization|DispatchQueue|UserDefaults|NotificationCenter|NSNumber|NSNull|DateFormatter|'
                          r'ISO8601DateFormatter|Calendar|TimeZone|Locale|UUID|NumberFormatter|Decimal|NSString|FileManager|'
                          r'Bundle|ProcessInfo|Timer|NSObject|CharacterSet|NSRegularExpression|OperationQueue|Thread|'
                          r'TimeInterval|URLComponents|URLQueryItem|HTTPURLResponse)\b')
IMPORT_RE = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*import\s+(?:(?:struct|class|enum|func|protocol|typealias|var|let)\s+)?(\w+)', re.M)
for f, text in src.items():
    if set(IMPORT_RE.findall(text)) & {'Foundation', 'SwiftUI', 'UIKit'}: continue
    m = FOUNDATION_T.search(re.sub(r'//.*', '', text))
    if m:
        add('ИМПОРТ', f, 1, f'{m.group(1)} без import Foundation — добавить import Foundation')

# 12) АТРИБУТ: присваивание атрибута AttributedString по короткому имени (underlineStyle/foregroundColor/…)
#     — имя есть и в SwiftUIAttributes, и в UIKitAttributes → «ambiguous use»; в файле без SwiftUI/UIKit
#     атрибута нет вовсе (ChatLinks.swift продавца, 02.12.2026). Писать явно:
#     attr[r][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
ATTR_SHORT = re.compile(r'\]\s*\.\s*(underlineStyle|strikethroughStyle|foregroundColor|backgroundColor|font|kern|tracking|baselineOffset)\s*=\s*\.')  # справа неявный член (.single/.red) — тип не снимает неоднозначность
for f, text in src.items():
    for i, ln in enumerate(text.split('\n'), 1):
        s = re.sub(r'//.*', '', ln)
        m = ATTR_SHORT.search(s)
        if m:
            add('АТРИБУТ', f, i, f'.{m.group(1)} у AttributedString по короткому имени — указать AttributeScopes.SwiftUIAttributes.…Attribute.self')

# 13) ЛИТЕРАЛ: обычная строка "…" не закрыта до конца строки (настоящий перевод строки внутри
#     литерала вместо \n) — «unterminated string literal». Агенты трижды записали так за 02.12.2026.
#     Многострочные """…""" и #"…"# пропускаем.
def _unterminated(line):
    i, n = 0, len(line)
    stack = []           # 'S' — внутри строки, ('I', depth) — внутри \( … )
    while i < n:
        c = line[i]
        top = stack[-1] if stack else None
        if top == 'S':
            if c == '\\':
                if i + 1 < n and line[i + 1] == '(':
                    stack.append(['I', 1]); i += 2; continue
                i += 2; continue
            if c == '"':
                stack.pop()
            i += 1; continue
        # вне строки (или внутри интерполяции)
        if c == '/' and i + 1 < n and line[i + 1] == '/':
            break
        if c == '"':
            if line.startswith('"""', i):
                return False
            stack.append('S'); i += 1; continue
        if isinstance(top, list):
            if c == '(':
                top[1] += 1
            elif c == ')':
                top[1] -= 1
                if top[1] == 0:
                    stack.pop()
        i += 1
    return bool(stack) and stack[-1] == 'S'

for f, text in src.items():
    in_multi = False
    for i, ln in enumerate(text.split('\n'), 1):
        if ln.count('"""') % 2 == 1:
            in_multi = not in_multi
            continue
        if in_multi or '#"' in ln or '"#' in ln:
            continue
        if _unterminated(ln.rstrip('\r')):
            add('ЛИТЕРАЛ', f, i, 'строка "…" не закрыта — перевод строки внутри литерала? писать \\n')

# 14. ГЛОБАЛЬНАЯ ФУНКЦИЯ: min(…)/max(…) без «Swift.» внутри extension Array/Collection/Sequence/Set/Dictionary —
#     имя находит метод Sequence.min()/max() и Xcode 27 падает «use of 'min' refers to instance method»
#     (продавец iOS, Codemagic сборка 13, дерево категорий). Писать Swift.min / Swift.max.
_EXT_SEQ = re.compile(r'^\s*(?:public |private |fileprivate |internal )?extension\s+(?:Array|Collection|Sequence|Set|Dictionary|RandomAccessCollection|BidirectionalCollection|MutableCollection|RangeReplaceableCollection|ArraySlice|ContiguousArray)\b')
for f, text in src.items():
    depth = 0
    ext_at = None
    for i, ln in enumerate(text.split('\n'), 1):
        code = ln.split('//')[0]
        if ext_at is None and _EXT_SEQ.match(code):
            ext_at = depth
        if ext_at is not None:
            for m in re.finditer(r'(?<![\.\w])(min|max)\(', code):
                add('ГЛОБ.ФУНКЦИЯ', f, i, f'{m.group(1)}(…) внутри extension коллекции — писать Swift.{m.group(1)}(…)')
        depth += code.count('{') - code.count('}')
        if ext_at is not None and depth <= ext_at and '}' in code:
            ext_at = None

# 15. СКЛЕЕННЫЕ СТРОКИ: правка съела перевод строки — «self.a = x                    self.b = y» или
#     «self.order = o                    }». Компилятор: «Consecutive statements on a line must be separated by ';'»
#     (покупатель iOS, круг Ц, OrderDetailView:302 — нашло только ревью). Признак: присваивание или вызов,
#     затем 6+ пробелов и начало новой инструкции или «}» в той же строке (выровненные case … return не трогаем).
_GLUED = re.compile(r'^\s*(?!case\b|default\b)[^/"]*?[\w\)\]\?!"](\s{6,})(self\.\w|let\s|var\s|guard\s|if\s|await\s|return\b|try\s|\}\s*$)')
for f, text in src.items():
    for i, ln in enumerate(text.split('\n'), 1):
        code = ln.rstrip('\r')
        if code.lstrip().startswith('//'):
            continue
        code = code.split(' //')[0]
        if '=' not in code and '(' not in code:
            continue
        if _GLUED.match(code):
            add('СКЛЕЙКА', f, i, 'две инструкции в одной строке через пробелы — пропал перевод строки')

out.sort(key=lambda p: (p[0], p[1], p[2]))
for kind, f, line, msg in out:
    print(f'{kind:12} {f}:{line}  {msg}')
print(f'\nфайлов проверено: {len(files)}, замечаний: {len(out)}')
sys.exit(1 if out else 0)
