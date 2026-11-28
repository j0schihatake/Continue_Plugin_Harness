#!/usr/bin/env bash
# ProcessWatch: подавить баннеры для процессов внутри Docker-контейнеров,
# когда старый фильтр по `docker-*.scope` не срабатывает (cgroupns=private даёт `0::/`).
#
# События НЕ пропадают: они по-прежнему пишутся в /var/log/processwatch/events-*.jsonl
# с полями notification="log-only" и quiet_reason="container-process".
#
# Что меняется: в функцию quiet_reason() после проверки docker-*.scope добавляется
# проверка родителя (containerd-shim / containerd-shim-runc-v2) и cgroup родителя.
#
# Запуск:  sudo bash ~/Program/apply-processwatch-quiet.sh
# Откат:   sudo cp /opt/processwatch/processwatch.py.bak-<дата> /opt/processwatch/processwatch.py
#          sudo systemctl restart processwatch.service
set -euo pipefail

TARGET=/opt/processwatch/processwatch.py
[[ $EUID -eq 0 ]] || { echo "нужен root: sudo bash $0" >&2; exit 1; }
[[ -f $TARGET ]] || { echo "нет файла $TARGET" >&2; exit 1; }

python3 - "$TARGET" <<'PY'
import datetime
import pathlib
import shutil
import sys

path = pathlib.Path(sys.argv[1])
src = path.read_text()

if 'containerd-shim' in src:
    print('уже пропатчено — ничего не меняю')
    raise SystemExit(0)

anchor = (
    "    if any(unit.startswith('docker-') and unit.endswith('.scope') for unit in units):\n"
    "        return 'container-process'\n"
)
addition = (
    "    # Контейнер без видимого docker-*.scope (cgroupns=private): смотрим родителя.\n"
    "    for parent in parents or []:\n"
    "        exe = parent.get('exe') or ''\n"
    "        name = parent.get('name') or ''\n"
    "        cgroup = parent.get('cgroup') or ''\n"
    "        if name.startswith('containerd-shim') or exe.endswith('/containerd-shim-runc-v2'):\n"
    "            return 'container-process'\n"
    "        if 'docker' in cgroup or 'containerd' in cgroup:\n"
    "            return 'container-process'\n"
)

if anchor not in src:
    print('НЕ найден якорь в quiet_reason() — файл изменился, патч не применяю', file=sys.stderr)
    raise SystemExit(2)

new = src.replace(anchor, anchor + addition, 1)
compile(new, str(path), 'exec')  # синтаксис проверяем ДО записи

stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
backup = path.with_name(path.name + '.bak-' + stamp)
shutil.copy2(path, backup)

tmp = path.with_name(path.name + '.tmp')
tmp.write_text(new)
tmp.replace(path)  # атомарная подмена

print('бэкап:  ', backup)
print('патч:   ', path)
PY

echo
echo 'Проверка логики (импорт функции без запуска сервиса):'
python3 - "$TARGET" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location('pw', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

container = mod.quiet_reason(
    {'cgroup': '0::/', 'exe': '/usr/bin/bash'},
    [{'name': 'containerd-shim-runc-v2', 'exe': '/usr/bin/containerd-shim-runc-v2',
      'cgroup': '/system.slice/docker-abc.scope'}],
)
normal = mod.quiet_reason(
    {'cgroup': '0::/user.slice/user-1000.slice/session-2.scope', 'exe': '/usr/bin/bash'},
    [{'name': 'gnome-terminal-', 'exe': '/usr/bin/gnome-terminal-server',
      'cgroup': '/user.slice/user-1000.slice/session-2.scope'}],
)

print('  контейнерный bash ->', container)
print('  обычный терминал  ->', normal)
ok = container == 'container-process' and normal is None
print('  ПРОВЕРКА:', 'OK' if ok else 'FAIL')
raise SystemExit(0 if ok else 3)
PY

echo
echo 'Перезапуск сервиса:'
systemctl restart processwatch.service
systemctl is-active processwatch.service
