"""Report source credential locations, never values; ignored data is not opened."""
import argparse
from pathlib import Path
import re
import subprocess

SECRET = re.compile(
    r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----|"
    r"\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{25,}|"
    r"\bgh[pousr]_[A-Za-z0-9]{25,}|\bgithub_pat_[A-Za-z0-9_]{30,}|"
    r"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|GOCSPX-[A-Za-z0-9_-]{15,}"
)


def inspect_source(path, text):
    return [(path, text.count("\n", 0, match.start()) + 1) for match in SECRET.finditer(text)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--include-untracked', action='store_true')
    args = parser.parse_args()
    findings = []
    command = ['git', 'ls-files', '--cached', '-z']
    if args.include_untracked:
        command.extend(['--others', '--exclude-standard'])
    files = subprocess.check_output(command).decode().split('\0')
    for name in sorted(set(filter(None, files))):
        path = Path(name)
        if ((path.name == '.env' or (path.name.startswith('.env.') and path.name not in {'.env.example', '.env.template', '.env.sample'})) or path.suffix in {'.pem', '.key', '.p12'}
                or ('tokens' in path.parts and path.suffix == '.json')
                or ('credentials' in path.parts)):
            findings.append((name, 'sensitive file must not be tracked'))
            continue  # Do not open credential/data files.
        if (path.suffix not in {'.py', '.dart', '.js', '.cjs', '.yaml', '.yml', '.toml'}
                or any(part in {'data', 'logs', 'build', '.dart_tool', 'node_modules'} for part in path.parts)
                or name.startswith('backend/ml/models/')):
            continue
        if path.is_file() and not path.is_symlink():
            findings.extend(inspect_source(name, path.read_text(encoding='utf-8')))
    for name, location in findings:
        print(f'{name}:{location}: suspected credential; value withheld')
    return 1 if findings else 0


if __name__ == '__main__':
    raise SystemExit(main())
