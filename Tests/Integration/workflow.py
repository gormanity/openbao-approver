"""Compile a standalone fixture. No production Keychain, receipt directory or endpoint."""
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def main():
    with tempfile.TemporaryDirectory(prefix='approver-workflow-') as temp:
        folder = Path(temp)
        contents = folder / 'Workflow.app/Contents'
        executable = contents / 'MacOS/Workflow'
        resources = contents / 'Resources'
        executable.parent.mkdir(parents=True)
        resources.mkdir()
        shutil.copyfile(ROOT / 'Resources/transport.py', resources / 'worker.py')
        shutil.copyfile(HERE / 'fixture_api.py', resources / 'transport.py')
        (resources / 'endpoint.json').write_text('{"username":"fixture"}')
        sources = list((ROOT / 'Sources/ApproverCore').glob('*.swift'))
        for name in ('Store.swift', 'Transport.swift'):
            source = ROOT / 'Sources/OpenBaoApprover' / name
            target = folder / name
            target.write_text(source.read_text().replace('import ApproverCore\n', ''))
            sources.append(target)
        subprocess.run(['/usr/bin/swiftc', '-swift-version', '5', '-parse-as-library',
                        '-target', platform.machine() + '-apple-macosx13.0',
                        '-module-cache-path', ROOT / '.build/workflow-cache',
                        *sources, HERE / 'workflow.swift', '-o', executable], check=True)
        subprocess.run([executable], cwd=folder, check=True)


if __name__ == '__main__':
    main()
