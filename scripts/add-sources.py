#!/usr/bin/env python3
"""AllPlayer.xcodeproj 에 Sources/<폴더>/*.swift 를 등록한다 (xcodegen 없이).
사용: scripts/add-sources.py AppleMusic   → Sources/AppleMusic 아래 swift 파일 전부를 target 에 추가(이미 있으면 건너뜀)."""
import hashlib, os, re, sys

folder = sys.argv[1]
proj = 'AllPlayer.xcodeproj/project.pbxproj'
s = open(proj).read()

def uid(seed):
    return hashlib.md5(seed.encode()).hexdigest()[:24].upper()

files = sorted(f for f in os.listdir(f'Sources/{folder}') if f.endswith(('.swift', '.m', '.h')))
TYPES = {'.swift': 'sourcecode.swift', '.m': 'sourcecode.c.objc', '.h': 'sourcecode.c.h'}
group_id = uid('group:' + folder)
refs, builds, children, sources = [], [], [], []
for f in files:
    ref, bld = uid(f'ref:{folder}/{f}'), uid(f'build:{folder}/{f}')
    if ref in s:
        continue
    ext = os.path.splitext(f)[1]
    refs.append(f'\t\t{ref} /* {f} */ = {{\n\t\t\tisa = PBXFileReference;\n\t\t\tlastKnownFileType = {TYPES[ext]};\n\t\t\tpath = {f};\n\t\t\tsourceTree = "<group>";\n\t\t}};\n')
    children.append(f'\t\t\t\t{ref} /* {f} */,\n')
    if ext == '.h':
        continue
    builds.append(f'\t\t{bld} /* {f} in Sources */ = {{\n\t\t\tisa = PBXBuildFile;\n\t\t\tfileRef = {ref} /* {f} */;\n\t\t}};\n')
    sources.append(f'\t\t\t\t{bld} /* {f} in Sources */,\n')

if not refs:
    print('nothing to add'); sys.exit(0)

s = s.replace('/* End PBXBuildFile section */', ''.join(builds) + '/* End PBXBuildFile section */', 1)
s = s.replace('/* End PBXFileReference section */', ''.join(refs) + '/* End PBXFileReference section */', 1)
if group_id not in s:
    grp = (f'\t\t{group_id} /* {folder} */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n' + ''.join(children) +
           f'\t\t\t);\n\t\t\tname = {folder};\n\t\t\tpath = {folder};\n\t\t\tsourceTree = "<group>";\n\t\t}};\n')
    s = s.replace('/* End PBXGroup section */', grp + '/* End PBXGroup section */', 1)
    # Sources 그룹(path = Sources, 메인 그룹의 자식)에 연결
    m = re.search(r'(\w{24}) /\* Sources \*/ = \{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = \(\n', s)
    s = s[:m.end()] + f'\t\t\t\t{group_id} /* {folder} */,\n' + s[m.end():]
else:
    m = re.search(re.escape(group_id) + r' /\* ' + folder + r' \*/ = \{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = \(\n', s)
    s = s[:m.end()] + ''.join(children) + s[m.end():]
m = re.search(r'isa = PBXSourcesBuildPhase;\n\t\t\tbuildActionMask = \d+;\n\t\t\tfiles = \(\n', s)
s = s[:m.end()] + ''.join(sources) + s[m.end():]
open(proj, 'w').write(s)
print('added', len(refs))
