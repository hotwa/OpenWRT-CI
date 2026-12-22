# oh-my-pi (omp) persistence note:
# omp stores config under ~/.omp/agent (/root/.omp -> /data/omp).
# Do NOT set global PI_CODING_AGENT_DIR here, as pi uses /data/pi/agent.
[ -r /var/run/data-runtime.env ] && [ ! -L /var/run/data-runtime.env ] && . /var/run/data-runtime.env

if [ "${DATA_RUNTIME_STATE:-}" = persistent ] && [ "${DATA_RUNTIME_ROOT:-}" = /data ]; then
	export OMP_HOME=/data/omp
fi
