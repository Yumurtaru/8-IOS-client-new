# Повторные имена типов верхнего уровня в одном модуле (struct/class/enum/actor/protocol/typealias).
# check_ios_build и ревью их не ловят: 01.12.2026 новый ChatMessage (чат города) совпал с ChatMessage чата заказа.
# Запуск: python -X utf8 tools/check_dup_types.py <repo>/Sources  → «dups: 0».
import os, re, sys, collections
root = sys.argv[1]
pat = re.compile(r'^(?:@\w+(?:\([^)]*\))?\s+)*((?:public|internal|private|fileprivate|final|open)\s+)*(struct|class|enum|actor|protocol|typealias)\s+([A-Za-z_]\w*)')
seen = collections.defaultdict(list)
for dp, _, fs in os.walk(root):
    for f in fs:
        if not f.endswith('.swift'): continue
        p = os.path.join(dp, f)
        for i, line in enumerate(open(p, encoding='utf-8', errors='replace'), 1):
            if line[:1].isspace(): continue  # only top-level
            m = pat.match(line)
            if not m: continue
            mods = line.split(m.group(2))[0]
            priv = 'private' in mods
            seen[m.group(3)].append((p.replace(root, ''), i, priv))
bad = 0
for name, locs in seen.items():
    pub = [l for l in locs if not l[2]]
    if len(pub) > 1 or (pub and len(locs) > 1 and any(l[0] == pub[0][0] for l in locs[1:]) ):
        bad += 1; print(name, locs)
print('dups:', bad)
