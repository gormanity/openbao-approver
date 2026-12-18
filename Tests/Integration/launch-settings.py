#!/usr/bin/env python3
"""Native lifecycle/menu checks with demo window content and no credentials."""
from pathlib import Path
import argparse
import platform
import plistlib
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / 'artifacts/launch-settings'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--accessibility', action='store_true')
    parser.add_argument('--full-launch', action='store_true', help='Check requiring macOS GUI application registration')
    parser.add_argument('--output', type=Path, default=OUTPUT)
    options = parser.parse_args()
    if options.accessibility: options.full_launch = True
    output = options.output.resolve()
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.TemporaryDirectory(prefix='compile-', dir=output) as temporary:
        folder = Path(temporary)
        sources = []
        for source in (ROOT / 'Sources/OpenBaoApprover').glob('*.swift'):
            text = source.read_text().replace('import ApproverCore\n', '')
            if source.name == 'App.swift':
                # Keep real views, but run only under this fixture's demo entry point.
                text = text.replace('@main struct OpenBaoApproverApp', 'struct OpenBaoApproverApp', 1)
                text += '''\nextension AppDelegate {
                    func readyForOffscreenFixture() { launchComplete = true }
                    var hasQueuedFixtureSettings: Bool { settingsRequestedBeforeLaunch }
                }\n'''
            target = folder / source.name
            target.write_text(text)
            sources.append(target)
        bundle = folder / 'LaunchChecks.app'
        (bundle / 'Contents/MacOS').mkdir(parents=True)
        (bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'org.example.OpenBaoApprover.LaunchChecks',
            'CFBundleName': 'OpenBao Approver Launch Checks',
            'CFBundleExecutable': 'launch-settings', 'CFBundlePackageType': 'APPL',
            'LSUIElement': True, 'NSHighResolutionCapable': True,
            'NSPrincipalClass': 'NSApplication', 'LSMinimumSystemVersion': '13.0',
        }))
        executable = bundle / 'Contents/MacOS/launch-settings' if options.full_launch else folder / 'launch-settings'
        arguments = ['/usr/bin/swiftc', '-swift-version', '5', '-parse-as-library',
                     '-target', platform.machine() + '-apple-macosx13.0',
                     '-module-cache-path', str(ROOT / '.build/launch-settings-cache')]
        arguments += [str(p) for p in (ROOT / 'Sources/ApproverCore').glob('*.swift')]
        arguments += [str(p) for p in sources]
        arguments += [str(ROOT / 'Tests/Integration/launch_settings.swift'), '-o', str(executable)]
        subprocess.run(arguments, check=True)
        # A real Cocoa launch needs a coherent bundle signature/Info identity.
        # This synthetic bundle has no provisioning profile or entitlements.
        if options.full_launch:
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(bundle)], check=True)
        if options.accessibility:
            with subprocess.Popen([executable, str(output), '--demo', '--ax-walk'], cwd=folder,
                                  stdin=subprocess.DEVNULL) as fixture:
                try:
                    subprocess.run(['/usr/bin/swift', ROOT / 'Tests/Integration/ax_walk.swift', str(fixture.pid)],
                                   timeout=45, check=True)
                finally:
                    fixture.terminate()
                    fixture.wait(timeout=5)
            return
        started = time.time_ns()
        subprocess.run([str(executable), str(output), '--demo', '--full-launch' if options.full_launch else '--routing-only'], check=True)
        report = output / ('result.json' if options.full_launch else 'routing-result.json')
        if not report.is_file() or report.stat().st_mtime_ns < started:
            raise RuntimeError('The native process exited without completing the launch/settings assertions')


if __name__ == '__main__':
    main()
