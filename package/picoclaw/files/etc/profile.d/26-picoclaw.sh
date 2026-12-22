# PicoClaw CLI paths: point interactive shells at persistent /data storage
# only when the verified /data mount contract is active.
[ -r /var/run/data-runtime.env ] && [ ! -L /var/run/data-runtime.env ] && . /var/run/data-runtime.env

if [ "${DATA_RUNTIME_STATE:-}" = persistent ] && [ "${DATA_RUNTIME_ROOT:-}" = /data ]; then
	export PICOCLAW_HOME=/data/agents/picoclaw
	export PICOCLAW_CONFIG=/data/agents/picoclaw/config/config.json
fi
