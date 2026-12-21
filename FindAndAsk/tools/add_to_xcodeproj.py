#!/usr/bin/env python3
"""
add_to_xcodeproj.py -- add the Find and Ask files to Skim.xcodeproj.

Reads every FindAndAsk/manifests/*.txt (format: FindAndAsk/DESIGN.md) and
edits project.pbxproj *textually*, inserting entries in Xcode's own format
and order, so the diff stays minimal:

  * a group "Find and Ask" (path FindAndAsk) in the project's main group,
    right after "Classes";
  * a PBXFileReference in that group for every `header` and `source` file;
  * a PBXBuildFile in the Skim application target's Sources phase for every
    `source` file (`test`-only files are never added);
  * for `framework Name [weak]` lines, the SDK framework in the app target's
    Frameworks phase (Weak attribute if requested) unless already linked;
  * for every `resource` path (a directory), a folder reference in the group
    and a PBXBuildFile in the app target's Resources phase, so the whole
    directory is copied into the app's Resources under its own name.

Object ids are deterministic (SHA-1 of a role + path), checked against every
id already in the file. Running it again changes nothing; running it after
manifests grow adds only the new files.

The app target is found as: the PBXNativeTarget listed in the root
PBXProject's `targets` whose productType is com.apple.product-type.application
and whose product is Skim.app (exactly one must match).

Usage:
  add_to_xcodeproj.py [--project path/to/project.pbxproj] [--check]
                      [--manifests dir] [--quiet]

  --check   report what would change, write nothing; exit status 1 if
            something would change, 0 if the project is up to date.

Needs only the Python 3 standard library. If the `pbxproj` package is
installed, the result is additionally loaded with it and verified.
"""

import argparse
import hashlib
import os
import re
import sys

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
GROUP_NAME = "Find and Ask"
GROUP_PATH = "FindAndAsk"
APP_PRODUCT_TYPE = "com.apple.product-type.application"
APP_PRODUCT_NAME = "Skim.app"
MAIN_GROUP_ANCHOR = "Classes"  # the new group is inserted after this child

FILE_TYPES = {
    ".h": "sourcecode.c.h",
    ".m": "sourcecode.c.objc",
    ".c": "sourcecode.c.c",
    ".mm": "sourcecode.cpp.objcpp",
}
SOURCE_EXTENSIONS = {".m", ".c", ".mm"}

ID_RE = re.compile(r"\b[0-9A-F]{24}\b")


class ProjectError(Exception):
    pass


# --------------------------------------------------------------------------
# Manifests

def read_manifests(manifest_dir):
    """Returns (files, frameworks).
    files: dict path -> set(tags); frameworks: dict name -> weak(bool)."""
    files, frameworks = {}, {}
    if not os.path.isdir(manifest_dir):
        raise ProjectError("no manifest directory: %s" % manifest_dir)
    for fname in sorted(os.listdir(manifest_dir)):
        if not fname.endswith(".txt"):
            continue
        with open(os.path.join(manifest_dir, fname), encoding="utf-8") as f:
            for lineno, line in enumerate(f, 1):
                line = line.split("#", 1)[0].strip()
                if not line:
                    continue
                words = line.split()
                where = "%s:%d" % (fname, lineno)
                if words[0] == "framework":
                    if len(words) < 2 or len(words) > 3 or (len(words) == 3 and words[2] != "weak"):
                        raise ProjectError("%s: expected 'framework Name [weak]'" % where)
                    name = words[1]
                    if name.endswith(".framework"):
                        name = name[: -len(".framework")]
                    if not re.match(r"^[A-Za-z0-9_]+$", name):
                        raise ProjectError("%s: bad framework name %r" % (where, name))
                    # weak if any manifest asks for weak
                    frameworks[name] = frameworks.get(name, False) or len(words) == 3
                    continue
                path, tags = words[0], set(words[1:])
                unknown = tags - {"header", "source", "pure", "test", "resource"}
                if unknown:
                    raise ProjectError("%s: unknown tag(s) %s" % (where, ", ".join(sorted(unknown))))
                if not tags:
                    raise ProjectError("%s: no tags for %s" % (where, path))
                files.setdefault(path, set()).update(tags)
    return files, frameworks


def project_files(files):
    """Files that go into the Xcode project: (path, is_source) sorted by name."""
    result = []
    for path, tags in files.items():
        if "resource" in tags:
            continue  # see resource_folders
        if not ({"header", "source"} & tags):
            if "pure" in tags and "test" not in tags:
                print("warning: %s is tagged pure but not source: it will not be in the app" % path,
                      file=sys.stderr)
            continue  # test-only files are not added to the project
        if not path.startswith(GROUP_PATH + "/"):
            raise ProjectError("%s is outside %s/" % (path, GROUP_PATH))
        ext = os.path.splitext(path)[1]
        if ext not in FILE_TYPES:
            raise ProjectError("%s: unsupported file type %r" % (path, ext))
        is_source = "source" in tags
        if is_source and ext not in SOURCE_EXTENSIONS:
            raise ProjectError("%s is tagged source but is not a compilable file" % path)
        result.append((path, is_source))
    result.sort(key=lambda item: (os.path.basename(item[0]).lower(), item[0]))
    return result


def resource_folders(files):
    """Directories copied whole into the app's Resources: paths sorted by name."""
    result = []
    for path, tags in files.items():
        if "resource" not in tags:
            continue
        if tags != {"resource"}:
            raise ProjectError("%s: 'resource' cannot be combined with other tags" % path)
        if not path.startswith(GROUP_PATH + "/"):
            raise ProjectError("%s is outside %s/" % (path, GROUP_PATH))
        if not os.path.isdir(os.path.join(REPO_ROOT, path)):
            raise ProjectError("%s is tagged resource but is not a directory" % path)
        result.append(path.rstrip("/"))
    result.sort(key=lambda item: (os.path.basename(item).lower(), item))
    return result


# --------------------------------------------------------------------------
# Minimal OpenStep-plist parser (for reading the structure only)

TOKEN_RE = re.compile(r"""
    (?P<ws>\s+)
  | (?P<comment>/\*.*?\*/|//[^\n]*)
  | (?P<string>"(?:[^"\\]|\\.)*")
  | (?P<punct>[{}();=,])
  | (?P<word>[^\s{}();=,"]+)
""", re.S | re.X)


def tokenize(text):
    pos = 0
    out = []
    while pos < len(text):
        m = TOKEN_RE.match(text, pos)
        if not m:
            raise ProjectError("cannot tokenize at offset %d" % pos)
        kind = m.lastgroup
        if kind == "string":
            s = m.group()[1:-1]
            s = re.sub(r'\\(.)', lambda x: {"n": "\n", "t": "\t"}.get(x.group(1), x.group(1)), s)
            out.append(("s", s))
        elif kind in ("punct", "word"):
            out.append(("p" if kind == "punct" else "s", m.group()))
        pos = m.end()
    return out


def parse_plist(text):
    if text.startswith("// !$*UTF8*$!"):
        text = text[len("// !$*UTF8*$!"):]
    tokens = tokenize(text)
    pos = [0]

    def peek():
        return tokens[pos[0]] if pos[0] < len(tokens) else (None, None)

    def take(expected=None):
        tok = peek()
        if tok[0] is None:
            raise ProjectError("unexpected end of project file")
        if expected is not None and tok != ("p", expected):
            raise ProjectError("expected %r, got %r" % (expected, tok[1]))
        pos[0] += 1
        return tok

    def value():
        kind, val = take()
        if kind == "s":
            return val
        if val == "{":
            d = {}
            while peek() != ("p", "}"):
                k = take()
                if k[0] != "s":
                    raise ProjectError("bad key %r" % (k[1],))
                take("=")
                d[k[1]] = value()
                take(";")
            take("}")
            return d
        if val == "(":
            a = []
            while peek() != ("p", ")"):
                a.append(value())
                if peek() == ("p", ","):
                    take(",")
            take(")")
            return a
        raise ProjectError("unexpected %r" % val)

    root = value()
    if peek()[0] is not None:
        raise ProjectError("trailing content after root dictionary")
    return root


# --------------------------------------------------------------------------
# Text helpers

def quote(s):
    if s and re.match(r"^[A-Za-z0-9_$/:.]+$", s) and "//" not in s:
        return s
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def section_bounds(lines, name):
    begin = end = None
    for i, line in enumerate(lines):
        if line == "/* Begin %s section */" % name:
            begin = i
        elif line == "/* End %s section */" % name:
            end = i
            break
    if begin is None or end is None:
        return None
    return begin, end


def ensure_section(lines, name):
    """Returns (begin, end) of a section, creating an empty one in Xcode's
    alphabetical section order if needed."""
    b = section_bounds(lines, name)
    if b:
        return b
    names = []
    for i, line in enumerate(lines):
        m = re.match(r"^/\* Begin (\w+) section \*/$", line)
        if m:
            names.append((m.group(1), i))
    insert_at = None
    for other, i in names:
        if other > name:
            insert_at = i
            break
    if insert_at is None:
        # after the last section's End line
        last = names[-1][0]
        insert_at = section_bounds(lines, last)[1] + 2
    lines[insert_at:insert_at] = ["/* Begin %s section */" % name, "/* End %s section */" % name, ""]
    return insert_at, insert_at + 1


def insert_object_sorted(lines, section, obj_id, obj_lines):
    begin, end = ensure_section(lines, section)
    at = end
    for i in range(begin + 1, end):
        m = re.match(r"^\t\t([0-9A-F]{24}) ", lines[i])
        if m and m.group(1) > obj_id:
            at = i
            break
    lines[at:at] = obj_lines


def object_block(lines, obj_id):
    """(start, end_inclusive) line indexes of a multi-line object."""
    prefix = "\t\t%s " % obj_id
    for i, line in enumerate(lines):
        if line.startswith(prefix):
            if line.rstrip().endswith("};"):
                return i, i
            for j in range(i + 1, len(lines)):
                if lines[j] == "\t\t};":
                    return i, j
    raise ProjectError("object %s not found in text" % obj_id)


def list_bounds(lines, obj_id, key):
    """(open_line, close_line) of `key = (` ... `);` inside a multi-line object."""
    start, end = object_block(lines, obj_id)
    for i in range(start, end + 1):
        if lines[i] == "\t\t\t%s = (" % key:
            for j in range(i + 1, end + 1):
                if lines[j] == "\t\t\t);":
                    return i, j
    raise ProjectError("list %s not found in object %s" % (key, obj_id))


# --------------------------------------------------------------------------
# Main logic

class Editor:
    def __init__(self, text):
        self.original = text
        self.lines = text.split("\n")
        self.root = parse_plist(text)
        self.objects = self.root["objects"]
        self.existing_ids = set(self.objects.keys()) | set(ID_RE.findall(text))
        self.changes = []

    # -- identification ----------------------------------------------------

    def app_target(self):
        project = self.objects[self.root["rootObject"]]
        candidates = []
        for tid in project.get("targets", []):
            t = self.objects.get(tid, {})
            if t.get("isa") != "PBXNativeTarget" or t.get("productType") != APP_PRODUCT_TYPE:
                continue
            product = self.objects.get(t.get("productReference", ""), {})
            if product.get("path") == APP_PRODUCT_NAME:
                candidates.append(tid)
        if len(candidates) != 1:
            raise ProjectError("expected exactly one application target producing %s, found %d"
                               % (APP_PRODUCT_NAME, len(candidates)))
        return candidates[0]

    def phase(self, target_id, isa):
        phases = [p for p in self.objects[target_id]["buildPhases"] if self.objects[p]["isa"] == isa]
        if len(phases) != 1:
            raise ProjectError("target %s has %d %s phases" % (target_id, len(phases), isa))
        return phases[0]

    def main_group(self):
        return self.objects[self.root["rootObject"]]["mainGroup"]

    # -- ids -----------------------------------------------------------------

    def make_id(self, role, key, accept):
        """Deterministic id; `accept(obj)` says whether an existing object with
        that id is ours (from an earlier run), otherwise it is a collision."""
        n = 0
        while True:
            seed = "skask:%s:%s%s" % (role, key, "" if n == 0 else ":%d" % n)
            cand = hashlib.sha1(seed.encode("utf-8")).hexdigest()[:24].upper()
            if cand not in self.existing_ids:
                self.existing_ids.add(cand)
                return cand, False
            obj = self.objects.get(cand)
            if obj is not None and accept(obj):
                return cand, True
            n += 1

    # -- edits ---------------------------------------------------------------

    def ensure_group(self):
        main = self.main_group()
        for child in self.objects[main].get("children", []):
            g = self.objects.get(child, {})
            if g.get("isa") == "PBXGroup" and g.get("path") == GROUP_PATH:
                return child
        gid, _ = self.make_id("group", GROUP_PATH,
                              lambda o: o.get("isa") == "PBXGroup" and o.get("path") == GROUP_PATH)
        insert_object_sorted(self.lines, "PBXGroup", gid, [
            "\t\t%s /* %s */ = {" % (gid, GROUP_NAME),
            "\t\t\tisa = PBXGroup;",
            "\t\t\tchildren = (",
            "\t\t\t);",
            "\t\t\tname = %s;" % quote(GROUP_NAME),
            "\t\t\tpath = %s;" % quote(GROUP_PATH),
            "\t\t\tsourceTree = \"<group>\";",
            "\t\t};",
        ])
        self.objects[gid] = {"isa": "PBXGroup", "children": [], "name": GROUP_NAME,
                             "path": GROUP_PATH, "sourceTree": "<group>"}
        # into the main group, after the anchor (or at the start)
        open_i, close_i = list_bounds(self.lines, main, "children")
        at = open_i + 1
        for i in range(open_i + 1, close_i):
            if self.lines[i].endswith("/* %s */," % MAIN_GROUP_ANCHOR):
                at = i + 1
                break
        self.lines.insert(at, "\t\t\t\t%s /* %s */," % (gid, GROUP_NAME))
        self.objects[main]["children"].insert(0, gid)
        self.changes.append("add group \"%s\" (path %s) to the main group" % (GROUP_NAME, GROUP_PATH))
        return gid

    def child_name(self, oid):
        o = self.objects.get(oid, {})
        return o.get("name") or os.path.basename(o.get("path", ""))

    def add_child_sorted(self, group_id, child_id, name):
        open_i, close_i = list_bounds(self.lines, group_id, "children")
        at = close_i
        for i in range(open_i + 1, close_i):
            m = re.match(r"^\t\t\t\t([0-9A-F]{24}) ", self.lines[i])
            if m and self.child_name(m.group(1)).lower() > name.lower():
                at = i
                break
        self.lines.insert(at, "\t\t\t\t%s /* %s */," % (child_id, name))
        self.objects[group_id].setdefault("children", []).append(child_id)

    def append_to_phase(self, phase_id, bf_id, comment):
        open_i, close_i = list_bounds(self.lines, phase_id, "files")
        self.lines.insert(close_i, "\t\t\t\t%s /* %s */," % (bf_id, comment))
        self.objects[phase_id]["files"].append(bf_id)

    def build_file_for(self, phase_id, file_ref):
        for bf in self.objects[phase_id].get("files", []):
            if self.objects.get(bf, {}).get("fileRef") == file_ref:
                return bf
        return None

    def add_files(self, files, group_id, sources_phase):
        group_children = self.objects[group_id].get("children", [])
        for path, is_source in files:
            rel = path[len(GROUP_PATH) + 1:]
            name = os.path.basename(rel)
            ext = os.path.splitext(name)[1]
            ref = None
            for child in group_children:
                o = self.objects.get(child, {})
                if o.get("isa") == "PBXFileReference" and o.get("path") == rel:
                    ref = child
                    break
            if ref is None:
                ref, _ = self.make_id("fileref", path,
                                      lambda o: o.get("isa") == "PBXFileReference" and o.get("path") == rel)
                fields = "isa = PBXFileReference; fileEncoding = 4; lastKnownFileType = %s; " % FILE_TYPES[ext]
                if rel != name:
                    fields += "name = %s; " % quote(name)
                fields += "path = %s; sourceTree = \"<group>\"; " % quote(rel)
                insert_object_sorted(self.lines, "PBXFileReference", ref,
                                     ["\t\t%s /* %s */ = {%s};" % (ref, name, fields)])
                self.objects[ref] = {"isa": "PBXFileReference", "path": rel, "name": name}
                self.add_child_sorted(group_id, ref, name)
                self.changes.append("add file reference %s" % path)
            if is_source and self.build_file_for(sources_phase, ref) is None:
                bf, _ = self.make_id("buildfile-sources", path,
                                     lambda o, r=ref: o.get("isa") == "PBXBuildFile" and o.get("fileRef") == r)
                insert_object_sorted(self.lines, "PBXBuildFile", bf, [
                    "\t\t%s /* %s in Sources */ = {isa = PBXBuildFile; fileRef = %s /* %s */; };"
                    % (bf, name, ref, name)])
                self.objects[bf] = {"isa": "PBXBuildFile", "fileRef": ref}
                self.append_to_phase(sources_phase, bf, "%s in Sources" % name)
                self.changes.append("compile %s in the Skim app target" % path)

    def add_resources(self, folders, group_id, resources_phase):
        group_children = self.objects[group_id].get("children", [])
        for path in folders:
            rel = path[len(GROUP_PATH) + 1:]
            name = os.path.basename(rel)
            ref = None
            for child in group_children:
                o = self.objects.get(child, {})
                if o.get("isa") == "PBXFileReference" and o.get("path") == rel:
                    ref = child
                    break
            if ref is None:
                ref, _ = self.make_id("fileref", path,
                                      lambda o: o.get("isa") == "PBXFileReference" and o.get("path") == rel)
                # a folder reference: Xcode copies the directory as it is
                fields = "isa = PBXFileReference; lastKnownFileType = folder; "
                if rel != name:
                    fields += "name = %s; " % quote(name)
                fields += "path = %s; sourceTree = \"<group>\"; " % quote(rel)
                insert_object_sorted(self.lines, "PBXFileReference", ref,
                                     ["\t\t%s /* %s */ = {%s};" % (ref, name, fields)])
                self.objects[ref] = {"isa": "PBXFileReference", "path": rel, "name": name}
                self.add_child_sorted(group_id, ref, name)
                self.changes.append("add folder reference %s" % path)
            if self.build_file_for(resources_phase, ref) is None:
                bf, _ = self.make_id("buildfile-resources", path,
                                     lambda o, r=ref: o.get("isa") == "PBXBuildFile" and o.get("fileRef") == r)
                insert_object_sorted(self.lines, "PBXBuildFile", bf, [
                    "\t\t%s /* %s in Resources */ = {isa = PBXBuildFile; fileRef = %s /* %s */; };"
                    % (bf, name, ref, name)])
                self.objects[bf] = {"isa": "PBXBuildFile", "fileRef": ref}
                self.append_to_phase(resources_phase, bf, "%s in Resources" % name)
                self.changes.append("copy %s into the Skim app's Resources" % path)

    def framework_refs(self, fname):
        out = []
        for oid, o in self.objects.items():
            if o.get("isa") == "PBXFileReference" and os.path.basename(o.get("path", "")) == fname:
                out.append(oid)
        return sorted(out)

    def frameworks_group(self, frameworks_phase):
        """The group holding the app's linked Cocoa.framework (Linked Frameworks)."""
        cocoa = None
        for bf in self.objects[frameworks_phase].get("files", []):
            ref = self.objects.get(bf, {}).get("fileRef")
            if os.path.basename(self.objects.get(ref, {}).get("path", "")) == "Cocoa.framework":
                cocoa = ref
        for oid, o in self.objects.items():
            if o.get("isa") == "PBXGroup" and cocoa in o.get("children", []):
                return oid
        raise ProjectError("cannot find the group that holds Cocoa.framework")

    def add_frameworks(self, frameworks, frameworks_phase):
        for name in sorted(frameworks):
            weak = frameworks[name]
            fname = name + ".framework"
            refs = self.framework_refs(fname)
            linked = None
            for bf in self.objects[frameworks_phase].get("files", []):
                if self.objects.get(bf, {}).get("fileRef") in refs:
                    linked = bf
            if linked:
                attrs = self.objects[linked].get("settings", {}).get("ATTRIBUTES", [])
                if weak and "Weak" not in attrs:
                    print("warning: %s is already linked but not weak; left unchanged" % fname, file=sys.stderr)
                continue
            if refs:
                ref = refs[0]
            else:
                ref, _ = self.make_id("framework-ref", fname,
                                      lambda o: o.get("isa") == "PBXFileReference"
                                      and os.path.basename(o.get("path", "")) == fname)
                insert_object_sorted(self.lines, "PBXFileReference", ref, [
                    "\t\t%s /* %s */ = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; "
                    "name = %s; path = System/Library/Frameworks/%s; sourceTree = SDKROOT; };"
                    % (ref, fname, quote(fname), quote(fname))])
                self.objects[ref] = {"isa": "PBXFileReference", "name": fname,
                                     "path": "System/Library/Frameworks/" + fname}
                self.add_child_sorted_append(self.frameworks_group(frameworks_phase), ref, fname)
                self.changes.append("add framework reference %s" % fname)
            bf, _ = self.make_id("framework-buildfile", fname,
                                 lambda o, r=ref: o.get("isa") == "PBXBuildFile" and o.get("fileRef") == r)
            settings = " settings = {ATTRIBUTES = (Weak, ); };" if weak else ""
            insert_object_sorted(self.lines, "PBXBuildFile", bf, [
                "\t\t%s /* %s in Frameworks */ = {isa = PBXBuildFile; fileRef = %s /* %s */;%s };"
                % (bf, fname, ref, fname, settings)])
            self.objects[bf] = {"isa": "PBXBuildFile", "fileRef": ref}
            self.append_to_phase(frameworks_phase, bf, "%s in Frameworks" % fname)
            self.changes.append("link %s%s in the Skim app target" % (fname, " (weak)" if weak else ""))

    def add_child_sorted_append(self, group_id, child_id, name):
        # The framework groups are not sorted; Xcode appends.
        open_i, close_i = list_bounds(self.lines, group_id, "children")
        self.lines.insert(close_i, "\t\t\t\t%s /* %s */," % (child_id, name))
        self.objects[group_id].setdefault("children", []).append(child_id)

    def text(self):
        return "\n".join(self.lines)


# --------------------------------------------------------------------------
# Validation

def check_balance(text):
    depth = {"{": 0, "(": 0}
    pairs = {"}": "{", ")": "("}
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0:
                raise ProjectError("unterminated comment")
            i = j + 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif c in depth:
            depth[c] += 1
        elif c in pairs:
            depth[pairs[c]] -= 1
            if depth[pairs[c]] < 0:
                raise ProjectError("unbalanced %r at offset %d" % (c, i))
        i += 1
    if any(depth.values()):
        raise ProjectError("unbalanced braces/parentheses: %r" % depth)


def dangling_ids(text, objects):
    """24-hex ids referenced outside comments that are not objects here
    (remoteGlobalIDString values point into other projects and are skipped)."""
    stripped = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    stripped = re.sub(r"remoteGlobalIDString = [0-9A-F]{24};", "", stripped)
    return set(ID_RE.findall(stripped)) - set(objects)


def validate(original, new_text, files, frameworks, path_for_pbxproj=None, resources=()):
    check_balance(new_text)
    root = parse_plist(new_text)
    objects = root["objects"]
    before = dangling_ids(original, parse_plist(original)["objects"])
    after = dangling_ids(new_text, objects)
    if after - before:
        raise ProjectError("dangling object ids: %s" % ", ".join(sorted(after - before)))
    # every new object id is unique (dict would silently merge duplicates)
    keys = re.findall(r"^\t\t([0-9A-F]{24}) .*= \{", new_text, re.M)
    dups = {k for k in keys if keys.count(k) > 1}
    if dups:
        raise ProjectError("duplicate object ids: %s" % ", ".join(sorted(dups)))
    # structural check with our parser
    ed = Editor(new_text)
    target = ed.app_target()
    sources = ed.phase(target, "PBXSourcesBuildPhase")
    fw_phase = ed.phase(target, "PBXFrameworksBuildPhase")
    group = next((c for c in objects[ed.main_group()]["children"]
                  if objects[c].get("path") == GROUP_PATH), None)
    if group is None:
        raise ProjectError("group %s missing after edit" % GROUP_PATH)
    in_group = {objects[c].get("path"): c for c in objects[group]["children"]}
    compiled = {objects[bf]["fileRef"] for bf in objects[sources]["files"]}
    for path, is_source in files:
        rel = path[len(GROUP_PATH) + 1:]
        if rel not in in_group:
            raise ProjectError("%s not in group" % path)
        if is_source != (in_group[rel] in compiled):
            raise ProjectError("%s: Sources membership is wrong" % path)
    if resources:
        res_phase = ed.phase(target, "PBXResourcesBuildPhase")
        copied = {objects[bf]["fileRef"] for bf in objects[res_phase]["files"]}
        for path in resources:
            rel = path[len(GROUP_PATH) + 1:]
            if rel not in in_group:
                raise ProjectError("%s not in group" % path)
            if in_group[rel] not in copied:
                raise ProjectError("%s is not in the app's Resources phase" % path)
            if in_group[rel] in compiled:
                raise ProjectError("%s must not be in the Sources phase" % path)
    # no other target compiles our files
    for tid in objects[root["rootObject"]]["targets"]:
        if tid == target:
            continue
        for ph in objects[tid].get("buildPhases", []):
            for bf in objects[ph].get("files", []):
                if objects.get(bf, {}).get("fileRef") in in_group.values():
                    raise ProjectError("a Find and Ask file is in another target (%s)" % tid)
    linked = {os.path.basename(objects.get(objects[bf]["fileRef"], {}).get("path", ""))
              for bf in objects[fw_phase]["files"]}
    for name in frameworks:
        if name + ".framework" not in linked:
            raise ProjectError("%s.framework not linked" % name)
    report = ["structure OK (own parser): target %s, %d files in group, %d compiled"
              % (target, len(in_group), len([p for p, s in files if s]))]

    # independent check with the pbxproj package, if available
    try:
        import pbxproj  # noqa: F401
    except ImportError:
        report.append("pbxproj package not installed: skipped its check")
        return report
    import tempfile
    tmp = None
    try:
        if path_for_pbxproj is None:
            fd, tmp = tempfile.mkstemp(suffix=".pbxproj")
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(new_text)
            path_for_pbxproj = tmp
        proj = pbxproj.XcodeProject.load(path_for_pbxproj)
        t = proj.get_target_by_name("Skim")
        if t is None or t.get_id() != target or t.productType != APP_PRODUCT_TYPE:
            raise ProjectError("pbxproj: target 'Skim' is not %s" % target)
        src_phase = [proj.objects[p] for p in t.buildPhases if proj.objects[p].isa == "PBXSourcesBuildPhase"][0]
        names = set()
        for bf in src_phase.files:
            ref = proj.objects[proj.objects[bf].fileRef]
            names.add(ref.path)
        missing = [p for p, s in files if s and p[len(GROUP_PATH) + 1:] not in names]
        if missing:
            raise ProjectError("pbxproj: not in Skim's Sources phase: %s" % ", ".join(missing))
        groups = proj.get_groups_by_path(GROUP_PATH)
        if len(groups) != 1:
            raise ProjectError("pbxproj: expected one group with path %s, found %d" % (GROUP_PATH, len(groups)))
        report.append("pbxproj package: loaded; %d sources in target 'Skim' Sources phase; group OK"
                      % len([p for p, s in files if s]))
    finally:
        if tmp:
            os.unlink(tmp)
    return report


# --------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--project", default=os.path.join(REPO_ROOT, "Skim.xcodeproj", "project.pbxproj"),
                    help="project.pbxproj to edit (or a .xcodeproj directory)")
    ap.add_argument("--manifests", default=os.path.join(REPO_ROOT, "FindAndAsk", "manifests"))
    ap.add_argument("--check", action="store_true", help="report changes, write nothing")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    path = args.project
    if os.path.isdir(path):
        path = os.path.join(path, "project.pbxproj")
    try:
        with open(path, encoding="utf-8", newline="") as f:
            original = f.read()
        files_tags, frameworks = read_manifests(args.manifests)
        files = project_files(files_tags)
        resources = resource_folders(files_tags)

        ed = Editor(original)
        target = ed.app_target()
        sources = ed.phase(target, "PBXSourcesBuildPhase")
        fw_phase = ed.phase(target, "PBXFrameworksBuildPhase")
        if not args.quiet:
            print("app target: %s (%s), Sources phase %s, Frameworks phase %s"
                  % (target, ed.objects[target].get("name"), sources, fw_phase))
        if files or frameworks or resources:
            group = ed.ensure_group()
            ed.add_files(files, group, sources)
            ed.add_resources(resources, group, ed.phase(target, "PBXResourcesBuildPhase"))
            ed.add_frameworks(frameworks, fw_phase)
        new_text = ed.text()

        if new_text == original:
            print("up to date: nothing to change in %s" % path)
            return 0
        for c in ed.changes:
            print(("would " if args.check else "") + c)
        report = validate(original, new_text, files, frameworks, resources=resources)
        if not args.quiet:
            for line in report:
                print("validated: " + line)
        if args.check:
            print("%d change(s) pending; run without --check to apply" % len(ed.changes))
            return 1
        tmp_path = path + ".skask-tmp"
        with open(tmp_path, "w", encoding="utf-8", newline="") as f:
            f.write(new_text)
        os.replace(tmp_path, path)
        print("wrote %s (%d change(s))" % (path, len(ed.changes)))
        return 0
    except ProjectError as e:
        print("error: %s" % e, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
