#!/bin/bash
# Stops the SeBS object and NoSQL storage started by helpers/verify.sh.
# Usage: bash helpers/shutdown.sh
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"   # the repository root
ENV_FILE="$SCRIPT_DIR/.env"
if [[ ! -f "$ENV_FILE" ]]; then
	printf 'ERROR: %s is missing. Copy .env.example to .env and configure it.\n' "$ENV_FILE" >&2
	exit 1
fi
set -a
source "$ENV_FILE"
set +a
: "${SEBS_DIR:?Set SEBS_DIR in .env}"
SEBS="$SEBS_DIR"
cd "$SEBS"

PYTHON_VENV_DIR="$SEBS/python-venv/"
source "$PYTHON_VENV_DIR/bin/activate"


python3 -m sebs.cli storage stop all storage.json