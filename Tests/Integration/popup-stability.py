#!/usr/bin/env python3
"""Native popup regression checks; synthetic inbox, no approval/auth/API calls."""
from pathlib import Path
import argparse
import platform
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / 'artifacts/popup-stability'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=OUTPUT)
    output = parser.parse_args().output.resolve()
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.TemporaryDirectory(prefix='compile-', dir=output) as temporary:
        folder = Path(temporary)
        # Compile the actual app components alongside their core sources; the
        # app entry point is excluded so no status item or live inbox is opened.
        app_sources = []
        for source in (ROOT / 'Sources/OpenBaoApprover').glob('*.swift'):
            if source.name == 'App.swift':
                continue
            target = folder / source.name
            target.write_text(source.read_text().replace('import ApproverCore\n', ''))
            if source.name == 'Store.swift':
                # Hold a synthetic inspection open without accessing Keychain or a server.
                with target.open('a') as fixture:
                    fixture.write("""
extension Store {
    func simulateInspection(_ id: String, active: Bool) {
        if active { inspecting.insert(id) } else { inspecting.remove(id) }
    }
}
""")
            app_sources.append(target)
        executable = folder / 'popup-stability'
        arguments = ['/usr/bin/swiftc', '-swift-version', '5', '-parse-as-library',
                     '-target', platform.machine() + '-apple-macosx13.0',
                     '-module-cache-path', str(ROOT / '.build/popup-stability-cache')]
        arguments += [str(p) for p in (ROOT / 'Sources/ApproverCore').glob('*.swift')]
        arguments += [str(p) for p in app_sources]
        arguments += [str(ROOT / 'Tests/Integration/popup_stability.swift'), '-o', str(executable)]
        subprocess.run(arguments, check=True)
        for appearance in ('light', 'dark', 'light-contrast', 'dark-contrast'):
            destination = output / appearance
            destination.mkdir(mode=0o700, exist_ok=True)
            subprocess.run([str(executable), str(destination), appearance], check=True)


if __name__ == '__main__':
    main()
