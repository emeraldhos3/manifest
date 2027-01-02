#!/usr/bin/env python3
"""Validate the published main manifest and included projects without repo sync."""
from pathlib import Path
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
remotes = {}
projects = {}
defaults = {}
visited = set()


def visit(file):
    assert file not in visited, f'Repeated/cyclic include: {file}'
    visited.add(file)
    root = ET.parse(file).getroot()
    for default in root.findall('default'):
        defaults.update(default.attrib)
    for remote in root.findall('remote'):
        assert remote.attrib['name'] not in remotes, remote.attrib
        remotes[remote.attrib['name']] = remote.attrib
    for include in root.findall('include'):
        visit(ROOT / include.attrib['name'])
    for project in root.findall('project'):
        path = project.get('path', project.attrib['name'])
        assert path not in projects, f'Duplicate project path: {path}'
        projects[path] = project.attrib


visit(ROOT / 'default.xml')
for path, project in projects.items():
    remote = remotes[project.get('remote', defaults['remote'])]
    assert project.get('revision', remote.get('revision', defaults.get('revision'))), path
assert remotes['aosp']['revision'] == 'refs/tags/android-17.0.0_r2'
assert projects['vendor/lineage']['name'] == 'android_vendor_lineage'
assert projects['vendor/lineage']['remote'] == 'rising'
assert projects['build/make']['remote'] == 'rising'
assert projects['build/soong']['remote'] == 'rising'
assert projects['hardware/interfaces']['remote'] == 'rising'
assert projects['vendor/xiaomi/emerald']['revision'] == '104d1d80a5a677020f8eecc57c77be6af3db75fc'
assert projects['device/xiaomi/emerald-kernel']['revision'] == '1e03bda48bd234fef7a58b4fe1f7aeba55837c27'
for path in ['device/xiaomi/emerald', 'device/xiaomi/emerald-kernel',
             'vendor/xiaomi/emerald-camera', 'hardware/mediatek',
             'device/mediatek/sepolicy_vndr']:
    assert path in projects
device_xml = ET.parse(ROOT / 'snippets/emerald.xml').getroot()
device_project = next(p for p in device_xml.findall('project') if p.get('path') == 'device/xiaomi/emerald')
assert any(link.attrib == {'src': 'vendor-platform-deps', 'dest': 'vendor/xiaomi/emerald-platform-deps'}
           for link in device_project.findall('linkfile')), 'Fresh checkouts must create vendor dependency definitions'
print(f'PASS: {len(projects)} unique project paths; Android 17 QPR2/RisingOS base and private vendor pin checked')
