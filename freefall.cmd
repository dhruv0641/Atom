@echo off
"%~dp0.venv\Scripts\python.exe" -c "import os, sys; from pathlib import Path; from dotenv import dotenv_values; env = Path(sys.argv[1]); [os.environ.setdefault(k, v) for k, v in dotenv_values(env).items() if k and v] if env.is_file() else None; from freefall.cli import main; sys.exit(main(sys.argv[2:]))" "%~dp0.env" %*
