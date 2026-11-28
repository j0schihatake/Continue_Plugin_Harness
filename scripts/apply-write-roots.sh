#!/usr/bin/env bash
# dsh-auto-press: разрешить агенту ИЗМЕНЯТЬ файлы только внутри заданных корней
# (по умолчанию — только домашний каталог). Всё, что «выше» home — /etc, /usr, /mnt,
# /media, /var и т.п. — запрещено. ЧТЕНИЕ не ограничивается.
#
# Что делает:
#   1) добавляет в конфиг плагина настраиваемый список writeRoots;
#   2) для файловых инструментов (write/edit/apply_patch/…) запрещает запись вне этих корней;
#   3) для bash запрещает команды, которые пишут (>, tee, cp, mv, rm, sed -i, …) и содержат
#      абсолютный путь вне этих корней;
#   4) прописывает writeRoots=["/home/j0schi"] в ~/.dsh/auto-press/config.json;
#   5) делает бэкапы обоих файлов и проверяет синтаксис через node --check.
#
# Запуск:  sudo bash ~/Program/apply-write-roots.sh
# Откат:   sudo cp <бэкап index.mjs> …/dsh-auto-press/src/index.mjs
#          sudo cp <бэкап config.json> ~/.dsh/auto-press/config.json
#          перезапустить dsh web
#
# ВАЖНО: плагин читает config.json при загрузке — изменения начнут действовать
# после перезапуска dsh web. Если агенту нужно писать в /tmp, добавьте "/tmp"
# в writeRoots.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "нужен root: sudo bash $0" >&2; exit 1; }

PLUGIN=${SUDO_USER:+/home/$SUDO_USER}/.dsh/profiles/web/node_modules/dsh-auto-press/src/index.mjs
[[ -f $PLUGIN ]] || PLUGIN=/home/j0schi/.dsh/profiles/web/node_modules/dsh-auto-press/src/index.mjs
CONFIG=/home/j0schi/.dsh/auto-press/config.json
[[ -f $PLUGIN ]] || { echo "не найден $PLUGIN" >&2; exit 1; }
[[ -f $CONFIG ]] || { echo "не найден $CONFIG" >&2; exit 1; }

echo "Плагин: $PLUGIN"
echo "Конфиг: $CONFIG"
echo

python3 - "$PLUGIN" "$CONFIG" <<'PY'
import datetime
import json
import pathlib
import shutil
import sys

plugin_path = pathlib.Path(sys.argv[1])
config_path = pathlib.Path(sys.argv[2])
stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')

src = plugin_path.read_text()

if 'writeRoots' in src:
    print('Плагин уже содержит writeRoots — правку кода пропускаю.')
else:
    # ── 1. DEFAULTS: добавить writeRoots, чтобы fallback-конфиг не падал ──
    defaults_old = ("const DEFAULTS = { goalLock: true, lockPerms: true, strictOutside: true, "
                    "lockPlugins: true, approveWithoutTab: false, paranoid: false, "
                    "protectedPaths: [], extraRoots: [] }")
    defaults_new = defaults_old.replace('extraRoots: [] }', 'extraRoots: [], writeRoots: [] }')
    if defaults_old not in src:
        print('НЕ найден DEFAULTS — файл изменился, прерываю', file=sys.stderr)
        raise SystemExit(2)
    src = src.replace(defaults_old, defaults_new, 1)

    # ── 2. loadConfig: читать writeRoots (с раскрытием ~) ──
    cfg_old = ("      extraRoots: Array.isArray(raw.extraRoots)\n"
               "        ? raw.extraRoots.filter((p) => typeof p === 'string' && p.trim())\n"
               "        : [],\n")
    cfg_new = cfg_old + (
        "      // Корни, внутри которых агенту разрешено изменять файлы. Пусто = без ограничения.\n"
        "      writeRoots: Array.isArray(raw.writeRoots)\n"
        "        ? raw.writeRoots\n"
        "          .filter((p) => typeof p === 'string' && p.trim())\n"
        "          .map((p) => p.replace(/^~(?=\\/|$)/, os.homedir()))\n"
        "        : [],\n")
    if cfg_old not in src:
        print('НЕ найден блок extraRoots в loadConfig — прерываю', file=sys.stderr)
        raise SystemExit(3)
    src = src.replace(cfg_old, cfg_new, 1)

    # ── 3. Файловые инструменты: запрет записи вне корней ──
    file_anchor = (
        "        if (hit) {\n"
        "          return {\n"
        "            kind: 'deny',\n"
        "            reason: `Файл «${target}» защищён от изменений агентом (кнопка «Файлы»). `\n"
        "              + 'Попросите пользователя снять галку с этого файла, если правка действительно нужна.',\n"
        "          }\n"
        "        }\n")
    file_add = (
        "        if (target && Array.isArray(cfg.writeRoots) && cfg.writeRoots.length\n"
        "          && !underRoots(target, cfg.writeRoots)) {\n"
        "          return {\n"
        "            kind: 'deny',\n"
        "            reason: `Запись вне разрешённых корней (${cfg.writeRoots.join(', ')}): «${target}». `\n"
        "              + 'Изменять файлы разрешено только внутри этих каталогов.',\n"
        "          }\n"
        "        }\n")
    if file_anchor not in src:
        print('НЕ найден блок protectedPaths в обработчике файлов — прерываю', file=sys.stderr)
        raise SystemExit(4)
    src = src.replace(file_anchor, file_anchor + file_add, 1)

    # ── 4. bash: запрет пишущих команд с абсолютным путём вне корней ──
    bash_anchor = (
        "        if ((cmd.includes(DIR) || cmd.includes('auto-press')) && BASH_WRITE.test(cmd)) {\n"
        "          return {\n"
        "            kind: 'deny',\n"
        "            reason: 'Настройки плагина защищены: менять его config.json командой агенту нельзя.',\n"
        "          }\n"
        "        }\n")
    bash_add = (
        "        // Запись вне разрешённых корней: проверяем только пишущие команды.\n"
        "        if (Array.isArray(cfg.writeRoots) && cfg.writeRoots.length && BASH_WRITE.test(cmd)) {\n"
        "          const outside = cmd\n"
        "            .split(/\\s+/)\n"
        "            .map((t) => t.replace(/^[\"'()`]+|[\"'()`,]+$/g, ''))\n"
        "            .map((t) => (t === '~' ? os.homedir()\n"
        "              : t.startsWith('~/') ? path.join(os.homedir(), t.slice(2)) : t))\n"
        "            .find((t) => t.startsWith('/') && !underRoots(t, cfg.writeRoots))\n"
        "          if (outside) {\n"
        "            return {\n"
        "              kind: 'deny',\n"
        "              reason: `Запись вне разрешённых корней (${cfg.writeRoots.join(', ')}): «${outside}». `\n"
        "                + 'Чтение разрешено, изменять можно только внутри этих каталогов.',\n"
        "            }\n"
        "          }\n"
        "        }\n")
    if bash_anchor not in src:
        print('НЕ найден блок auto-press в обработчике bash — прерываю', file=sys.stderr)
        raise SystemExit(5)
    src = src.replace(bash_anchor, bash_anchor + bash_add, 1)

    compile(src, str(plugin_path), 'exec')  # синтаксис ДО записи
    backup = plugin_path.with_name(plugin_path.name + '.bak-' + stamp)
    shutil.copy2(plugin_path, backup)
    tmp = plugin_path.with_name(plugin_path.name + '.tmp')
    tmp.write_text(src)
    tmp.replace(plugin_path)
    print('бэкап плагина:', backup)

# ── 5. Конфиг: включить ограничение ──
cfg = json.loads(config_path.read_text())
if not cfg.get('writeRoots'):
    cfg_backup = config_path.with_name(config_path.name + '.bak-' + stamp)
    shutil.copy2(config_path, cfg_backup)
    cfg['writeRoots'] = ['/home/j0schi']
    config_path.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + '\n')
    print('бэкап конфига:', cfg_backup)
    print('writeRoots =', cfg['writeRoots'])
else:
    print('writeRoots уже задан:', cfg['writeRoots'])
PY

echo
echo 'Проверка синтаксиса:'
NODE=$(command -v node || echo /home/j0schi/.local/share/deepseek-runtime/node_modules/node/bin/node)
"$NODE" --check "$PLUGIN" && echo '  OK (node --check)'

echo
echo 'Готово. Чтобы изменения заработали, перезапустите dsh web:'
echo '  systemctl --user restart deepseek-harness'
echo
echo 'Настройка — в ~/.dsh/auto-press/config.json, ключ writeRoots:'
echo '  ["/home/j0schi"]              — только домашний каталог'
echo '  ["/home/j0schi", "/tmp"]      — плюс временный каталог'
