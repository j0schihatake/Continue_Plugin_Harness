#!/usr/bin/env bash
# dsh-auto-press: точное сопоставление protectedPaths в bash-командах.
#
# Проблема: плагин сравнивает команду и с полным путём, и с basename. Для "/mnt/D"
# basename — «D», поэтому блокировались ЛЮБЫЕ команды со строчной «D» в пути/тексте,
# не являющиеся одиночной читающей командой: mkdir .../Develop/new, node .../Develop/app.js,
# echo D, cd .../Develop && ls. При этом реальные обращения к /mnt/D и так ловятся
# полным путём.
#
# Решение: basename учитывать только если имя различимое (>= 3 символов или содержит
# точку) и стоит ОТДЕЛЬНЫМ токеном (границы: пробел, кавычка, /, =, :, (, ), ,, ;, |, &).
# Односимвольные имена (D, a, x) сопоставляются только полным путём.
#
# Запуск:  sudo bash ~/Program/apply-protected-token-match.sh
# Откат:   sudo cp <бэкап index.mjs> /home/j0schi/.dsh/profiles/web/node_modules/dsh-auto-press/src/index.mjs
#          systemctl --user restart deepseek-harness
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "нужен root: sudo bash $0" >&2; exit 1; }
PLUGIN=/home/j0schi/.dsh/profiles/web/node_modules/dsh-auto-press/src/index.mjs
[[ -f $PLUGIN ]] || { echo "не найден $PLUGIN" >&2; exit 1; }

echo "Плагин: $PLUGIN"
echo

python3 - "$PLUGIN" <<'PY'
import datetime
import pathlib
import shutil
import sys

path = pathlib.Path(sys.argv[1])
src = path.read_text()

if 'baseRe' in src:
    print('уже пропатчено — ничего не меняю')
    raise SystemExit(0)

old = (
    "        for (const p of cfg.protectedPaths) {\n"
    "          const base = path.basename(p)\n"
    "          if (!cmd.includes(p) && !cmd.includes(base)) continue\n"
)

new = (
    "        for (const p of cfg.protectedPaths) {\n"
    "          // Полный путь — всегда. basename — только для различимых имён (>= 3 символов\n"
    "          // или с точкой) и только отдельным токеном: иначе «D» ловил бы «Develop»,\n"
    "          // «echo D» и подобное. Односимвольные имена — только полным путём.\n"
    "          const base = path.basename(p)\n"
    "          const esc = base.replace(/[.*+?^${}()|[\\]\\\\]/g, '\\\\$&')\n"
    "          const baseRe = (base.length >= 3 || base.includes('.'))\n"
    "            ? new RegExp(`(^|[\\\\s/\"'=:(])${esc}(?=$|[\\\\s/\"'),;|&])`)\n"
    "            : null\n"
    "          if (!cmd.includes(p) && !(baseRe && baseRe.test(cmd))) continue\n"
)

if old not in src:
    print('НЕ найден блок protectedPaths в обработчике bash — файл изменился, прерываю', file=sys.stderr)
    raise SystemExit(2)

patched = src.replace(old, new, 1)
compile(patched, str(path), 'exec')  # синтаксис ДО записи

stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
backup = path.with_name(path.name + '.bak-' + stamp)
shutil.copy2(path, backup)
tmp = path.with_name(path.name + '.tmp')
tmp.write_text(patched)
tmp.replace(path)

print('бэкап:', backup)
print('патч:  применён (полный путь + различимый basename отдельным токеном)')
PY

echo
echo 'Проверка синтаксиса:'
NODE=$(command -v node || echo /home/j0schi/.local/share/deepseek-runtime/node_modules/node/bin/node)
"$NODE" --check "$PLUGIN" && echo '  OK (node --check)'

echo
echo 'Проверка наличия правки:'
grep -c "baseRe" "$PLUGIN" || true

echo
echo 'Готово. Изменения заработают после перезапуска dsh web:'
echo '  systemctl --user restart deepseek-harness'
echo
echo 'После перезапуска /mnt/D по-прежнему защищён полным путём, а «Develop», «echo D»'
echo 'и прочие совпадения по букве «D» больше не блокируются.'
