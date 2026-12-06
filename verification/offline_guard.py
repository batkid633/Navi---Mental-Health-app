"""Pytest guard: deny network and access to the original checkout/data/credentials."""
import os
from pathlib import Path
import socket
import sys
import pytest

VIOLATIONS = []
SOURCE = Path(os.environ['NAVI_TEST_SOURCE_ROOT']).resolve()
SANDBOX = Path(os.environ['NAVI_TEST_SANDBOX']).resolve()


def audit(event, arguments):
    mutations = {'os.remove': (0,), 'os.rmdir': (0,), 'os.mkdir': (0,),
                 'os.rename': (0, 1), 'os.chmod': (0,), 'shutil.rmtree': (0,)}
    for index in mutations.get(event, ()):
        value = arguments[index]
        if isinstance(value, (str, bytes, os.PathLike)):
            path = Path(os.fsdecode(value)).resolve()
            if path != SANDBOX and SANDBOX not in path.parents:
                VIOLATIONS.append('filesystem mutation outside sandbox')
                raise PermissionError('Regression tests cannot mutate files outside their sandbox')
    if event == 'socket.connect':
        connection = arguments[0]
        if connection.family in (socket.AF_INET, socket.AF_INET6):
            VIOLATIONS.append('network connection')
            raise PermissionError('Regression tests must mock network clients')
    if event == 'open' and isinstance(arguments[0], (str, bytes, os.PathLike)):
        path = Path(os.fsdecode(arguments[0])).resolve()
        sensitive = (path.name == '.env' or path.name.startswith('.env.')
                     or path.name == 'application_default_credentials.json'
                     or (any(part in {'credentials', 'tokens', '.aws', '.ssh'} for part in path.parts) and SANDBOX not in path.parents)
                     or path.name in {'credentials.db', 'access_tokens.db'})
        mode, flags = arguments[1], arguments[2]
        writing = (isinstance(mode, str) and any(c in mode for c in 'wax+')) or bool(
            isinstance(flags, int) and flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC))
        if path == SOURCE or SOURCE in path.parents or sensitive or (writing and SANDBOX not in path.parents):
            VIOLATIONS.append('protected file access')
            raise PermissionError('Regression tests cannot read original checkout data or credentials')


def pytest_sessionstart(session):
    sys.addaudithook(audit)


def pytest_sessionfinish(session, exitstatus):
    if VIOLATIONS:
        reporter = session.config.pluginmanager.getplugin('terminalreporter')
        if reporter:
            reporter.write_line(f'SAFETY FAILURE: {len(VIOLATIONS)} blocked operations (values withheld)')
        session.exitstatus = 1


@pytest.fixture(autouse=True)
def isolated_test_state():
    # Clear per-process rate-limit state between API cases without disabling the
    # actual rate limiter; tests of it still exercise real middleware.
    for name in ('backend.app', 'app'):
        module = sys.modules.get(name)
        if module:
            windows = getattr(module, '_rate_limit_windows', None)
            if windows is not None:
                windows.clear()
    yield
