import re, sys

p = 'src/ios/Minis.xcodeproj/project.pbxproj'
s = open(p, encoding='utf-8').read()
build = 'AAE180152F8ECCF400B66650'
ref = 'AAE180142F8ECCF400B66650'
name = 'SessionCacheCostPolicy.swift'
if build in s or ref in s or name in s:
    print('already registered')
    sys.exit(0)

anchor = 'AADDA9E12F6ECCF400B66649 /* ThumbnailCache.swift in Sources */ = {isa = PBXBuildFile; fileRef = AADDA9E02F6ECCF400B66649 /* ThumbnailCache.swift */; };\n'
assert anchor in s
s = s.replace(anchor, anchor + '%s /* %s in Sources */ = {isa = PBXBuildFile; fileRef = %s /* %s */; };\n' % (build, name, ref, name), 1)

anchor2 = 'AADDA9E02F6ECCF400B66649 /* ThumbnailCache.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = ThumbnailCache.swift; sourceTree = "<group>"; };\n'
assert anchor2 in s
s = s.replace(anchor2, anchor2 + '%s /* %s */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = %s; sourceTree = "<group>"; };\n' % (ref, name, name), 1)

m = re.search(r'([ \t]*)AADDA9E02F6ECCF400B66649 /\* ThumbnailCache\.swift \*/,\n', s)
assert m
s = s[:m.end()] + '%s%s /* %s */,\n' % (m.group(1), ref, name) + s[m.end():]

m2 = re.search(r'([ \t]*)AADDA9E12F6ECCF400B66649 /\* ThumbnailCache\.swift in Sources \*/,\n', s)
assert m2
s = s[:m2.end()] + '%s%s /* %s in Sources */,\n' % (m2.group(1), build, name) + s[m2.end():]

open(p, 'w', encoding='utf-8', newline='').write(s)
print('registered', name)
