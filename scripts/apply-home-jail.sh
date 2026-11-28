#!/usr/bin/env bash
# dsh-auto-press: жёсткий «замок на home» — любой путь вне разрешённых корней запрещён.
#
# Добавляет в плагин:
#   allowRoots — корни, внутри которых агенту разрешено всё (по умолчанию ["/home/j0schi"]);
#   allowPaths — точечные исключения вне корней (по умолчанию /dev/null, /dev/stdin,
#                /dev/stdout, /dev/stderr, /tmp).
# Пустой allowRoots = ограничение выключено.
#
# Проверяется:
#   • аргументы file_path / path / target / workdir у любых инструментов (read, grep, glob, write, edit…);
#   • каждый токен bash-команды, похожий на абсолютный путь (~/…, --flag=/путь, >/путь).
#
# Порядок: собрать новый текст → node --check на временном файле → бэкап → подмена.
# Синтаксис проверяется ДО записи, поэтому сломанный файл не попадёт на место рабочего.
#
# Запуск:  sudo bash ~/Program/apply-home-jail.sh
# Откат:   sudo cp -p <бэкап index.mjs> /home/j0schi/.dsh/profiles/web/node_modules/dsh-auto-press/src/index.mjs
#          sudo cp -p <бэкап config.json> /home/j0schi/.dsh/auto-press/config.json
#          systemctl --user restart deepseek-harness
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "нужен root: sudo bash $0" >&2; exit 1; }

PLUGIN=/home/j0schi/.dsh/profiles/web/node_modules/dsh-auto-press/src/index.mjs
CONFIG=/home/j0schi/.dsh/auto-press/config.json
[[ -f $PLUGIN ]] || { echo "не найден $PLUGIN" >&2; exit 1; }
[[ -f $CONFIG ]] || { echo "не найден $CONFIG" >&2; exit 1; }

NODE=$(command -v node || echo /home/j0schi/.local/share/deepseek-runtime/node_modules/node/bin/node)
STAMP=$(date +%Y%m%d-%H%M%S)
NEW="$PLUGIN.new-$STAMP"
BACKUP="$PLUGIN.bak-$STAMP"

echo "Плагин: $PLUGIN"
echo

# ── 1. Собрать пропатченный текст во временный файл (ничего не меняя на месте) ──
python3 - "$PLUGIN" "$NEW" <<'PY'
import pathlib
import sys

src_path = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
src = src_path.read_text()

if 'jailHit' in src:
    print('плагин уже содержит jailHit — правка не нужна')
    raise SystemExit(0)

defaults_old = ("const DEFAULTS = { goalLock: true, lockPerms: true, strictOutside: true, "
                "lockPlugins: true, approveWithoutTab: false, paranoid: false, "
                "protectedPaths: [], extraRoots: [] }")
defaults_new = defaults_old.replace(
    'extraRoots: [] }',
    "extraRoots: [], allowRoots: [], allowPaths: "
    "['/dev/null', '/dev/stdin', '/dev/stdout', '/dev/stderr', '/tmp'] }")
if defaults_old not in src:
    print('НЕ найден DEFAULTS — файл изменился, прерываю', file=sys.stderr)
    raise SystemExit(2)
src = src.replace(defaults_old, defaults_new, 1)

cfg_old = ("      extraRoots: Array.isArray(raw.extraRoots)\n"
           "        ? raw.extraRoots.filter((p) => typeof p === 'string' && p.trim())\n"
           "        : [],\n")
cfg_new = cfg_old + (
    "      // Жёсткий замок: пути вне этих корней запрещены полностью (и чтение, и запись).\n"
    "      allowRoots: Array.isArray(raw.allowRoots)\n"
    "        ? raw.allowRoots\n"
    "          .filter((p) => typeof p === 'string' && p.trim())\n"
    "          .map((p) => p.replace(/^~(?=\\/|$)/, os.homedir()))\n"
    "        : [],\n"
    "      allowPaths: Array.isArray(raw.allowPaths)\n"
    "        ? raw.allowPaths\n"
    "          .filter((p) => typeof p === 'string' && p.trim())\n"
    "          .map((p) => p.replace(/^~(?=\\/|$)/, os.homedir()))\n"
    "        : ['/dev/null', '/dev/stdin', '/dev/stdout', '/dev/stderr', '/tmp'],\n")
if cfg_old not in src:
    print('НЕ найден блок extraRoots в loadConfig — прерываю', file=sys.stderr)
    raise SystemExit(3)
src = src.replace(cfg_old, cfg_new, 1)

handler_anchor = "  ctx.on('tools/pre-execute', async (exec, next) => {\n"
helper = (
    "  // «Замок на home»: ищем первый путь вне allowRoots/allowPaths.\n"
    "  function jailHit(tool, args, cwd) {\n"
    "    if (!Array.isArray(cfg.allowRoots) || !cfg.allowRoots.length) return null\n"
    "    const extra = Array.isArray(cfg.allowPaths) ? cfg.allowPaths : []\n"
    "    const allowed = (p) => underRoots(p, cfg.allowRoots) || underRoots(p, extra)\n"
    "    const raw = args && (args.file_path || args.path || args.target || args.workdir)\n"
    "    if (raw) {\n"
    "      const t = path.isAbsolute(String(raw)) ? String(raw)\n"
    "        : (cwd ? path.resolve(cwd, String(raw)) : '')\n"
    "      if (t && !allowed(t)) return t\n"
    "    }\n"
    "    if (tool === 'bash' && args && typeof args.command === 'string') {\n"
    "      for (const piece of args.command.split(/\\s+/)) {\n"
    "        let token = piece.replace(/^[0-9]*(>>|>|<)+/, '')\n"
    "        token = token.replace(/^[\\s(\"'`=:]+|[\\s)\"'`,;]+$/g, '')\n"
    "        if (token === '~') token = os.homedir()\n"
    "        else if (token.startsWith('~/')) token = path.join(os.homedir(), token.slice(2))\n"
    "        const eq = token.indexOf('=')\n"
    "        if (eq > 0 && token.slice(eq + 1).startsWith('/')) token = token.slice(eq + 1)\n"
    "        if (!token.startsWith('/')) continue\n"
    "        if (!allowed(token)) return token\n"
    "      }\n"
    "    }\n"
    "    return null\n"
    "  }\n\n")
if handler_anchor not in src:
    print('НЕ найден обработчик tools/pre-execute — прерываю', file=sys.stderr)
    raise SystemExit(4)
src = src.replace(handler_anchor, helper + handler_anchor, 1)

call_anchor = ("    const launchScript = cwd ? path.join(path.resolve(cwd), 'tools', 'launch_dev.sh') : ''\n"
               "    try {\n")
call = call_anchor + (
    "      const jail = jailHit(tool, args, cwd)\n"
    "      if (jail) {\n"
    "        return {\n"
    "          kind: 'deny',\n"
    "          reason: `Путь вне разрешённых корней (${cfg.allowRoots.join(', ')}): «${jail}». `\n"
    "            + 'Обращения к путям вне этих корней запрещены полностью.',\n"
    "        }\n"
    "      }\n")
if call_anchor not in src:
    print('НЕ найден якорь обработчика (launchScript) — прерываю', file=sys.stderr)
    raise SystemExit(5)
src = src.replace(call_anchor, call, 1)

out_path.write_text(src)
print('собран новый текст:', out_path)
PY

# ── 2. Проверить JS-синтаксис ДО установки ──
if [[ -f $NEW ]]; then
  if ! "$NODE" --check "$NEW"; then
    echo 'СИНТАКСИС НЕВЕРЕН — ничего не установлено, временный файл удалён' >&2
    rm -f "$NEW"
    exit 6
  fi
  echo 'синтаксис: OK (node --check на временном файле)'
  cp -p "$PLUGIN" "$BACKUP"
  mv "$NEW" "$PLUGIN"
  echo "бэкап: $BACKUP"
  echo 'плагин обновлён'
fi

# ── 3. Конфиг: включить замок ──
python3 - "$CONFIG" "$STAMP" <<'PY'
import json
import pathlib
import shutil
import sys

path = pathlib.Path(sys.argv[1])
stamp = sys.argv[2]
cfg = json.loads(path.read_text())
if cfg.get('allowRoots'):
    print('allowRoots уже задан:', cfg['allowRoots'])
    raise SystemExit(0)
backup = path.with_name(path.name + '.bak-' + stamp)
shutil.copy2(path, backup)
cfg['allowRoots'] = ['/home/j0schi']
cfg.setdefault('allowPaths', ['/dev/null', '/dev/stdin', '/dev/stdout', '/dev/stderr', '/tmp'])
path.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + '\n')
print('бэкап конфига:', backup)
print('allowRoots =', cfg['allowRoots'])
print('allowPaths =', cfg['allowPaths'])
PY

echo
echo 'Итоговая проверка:'
"$NODE" --check "$PLUGIN" && echo '  OK (node --check)'
grep -c jailHit "$PLUGIN" || true

echo
echo 'Готово. Изменения заработают после перезапуска dsh web:'
echo '  systemctl --user restart deepseek-harness'
