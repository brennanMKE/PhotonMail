"""Tests of install.sh, update.sh and remove.sh with an invented Mac. Run by scripts/check.sh.

The scripts do everything through their function `tool`. Here it asks `Mac`, below, over two pipes. A sandbox makes sure
of that: it lets bash start no other program and write no file, so a real `dscl`, `launchctl`, `chown` or `sudo` fails.
"""

import copy
import hashlib
import os
import pathlib
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import unittest

FOLDER = pathlib.Path(__file__).resolve().parent
SANDBOX = """(version 1) (allow default) (deny process-exec*) (allow process-exec* (literal "/bin/bash"))
             (deny file-write*) (allow file-write* (literal "/dev/null"))"""
NAME, PERSON = "_photonmail", 501
HOME, CONFIGURATION, DATA = "/Library/PhotonMail", "/private/etc/photonmail/photonmail.json", "/private/var/db/photonmail"
PROGRAM, LOGS = HOME + "/bin/photonmail", "/private/var/log/photonmail"
PLIST = "/Library/LaunchDaemons/co.sstools.PhotonMail.plist"
SOURCE = "/Users/ann/PhotonMail/.build/release/photonmail"
MACHO = b"\xcf\xfa\xed\xfe"
SERVICE = (FOLDER / "service.sh").read_text()

DRIVER = r"""
. "$1/service.sh" || exit 1
tool() {
    local out err status
    printf '%s\0' "$#" "$@" >&REQUEST
    IFS= read -r -d '' out <&ANSWER && IFS= read -r -d '' err <&ANSWER && IFS= read -r -d '' status <&ANSWER || return 97
    printf '%s' "$out"
    printf '%s' "$err" >&2
    return "$status"
}
folder=$1 verb=$2
shift 2
main "$verb" "$folder" "$@"; exit
"""


class Node:
    def __init__(self, kind, uid=0, gid=0, mode=0o755, data=b"", acl=()):
        self.kind, self.uid, self.gid, self.mode, self.data, self.acl = kind, uid, gid, mode, data, list(acl)

    def __eq__(self, other):
        return vars(self) == vars(other)

    def __repr__(self):
        return f"{self.kind} {self.uid}:{self.gid} {self.mode:o} {self.data[:20]}"


class Failure(Exception):
    def __init__(self, text, status=1):
        super().__init__(text)
        self.status = status


class Mac:
    """The files, users and services that the scripts see and change."""

    CHANGES = {"write", "chmod", "chown", "cp", "mkdir", "mv", "rm", "as-service", "dscl -create", "dscl -delete",
               "launchctl bootout", "launchctl bootstrap", "launchctl enable"}

    def __init__(self):
        self.uid = 0
        self.files = {path: Node("folder") for path in (
            "/", "/Library", "/Library/LaunchDaemons", "/private", "/private/etc", "/private/var", "/private/var/db", "/private/var/log")}
        for path in ("/Users", "/Users/ann"):
            self.files[path] = Node("folder", 0 if path == "/Users" else PERSON)
        self.files[SOURCE] = Node("file", PERSON, 20, 0o755, MACHO + b"one")
        for name in ("service", "install", "update", "remove"):
            # Not the real text, because bash reads each byte with a call of its own.
            self.files[str(FOLDER / f"{name}.sh")] = Node("file", PERSON, 20, 0o755, f"#!/bin/bash\n# {name}, 100% 'as is' \\n $HOME\n\n".encode())
        self.users = {"root": {"UniqueID": "0", "PrimaryGroupID": "0"}, "_www": {"UniqueID": "70", "PrimaryGroupID": "70"},
                      "ann": {"UniqueID": str(PERSON), "PrimaryGroupID": "20"}}
        self.groups = {"wheel": {"PrimaryGroupID": "0", "GroupMembership": "root"}, "_www": {"PrimaryGroupID": "70"}, "staff": {"PrimaryGroupID": "20"}}
        self.running = None          # the bytes of the program that the service runs
        self.disabled = False
        self.lingers = 0             # how often the service is still there after it was asked to stop
        self.refuses_configuration = False
        self.has_other_process = False
        self.fail_at = None          # the number of the change that fails
        self.before = None           # called with each change before it is made
        self.calls, self.changes, self.mistakes = [], [], []
        self.pid = None

    # What the scripts call

    def call(self, *arguments):
        name, *rest = arguments
        kind = f"{name} {rest[0] if name == 'launchctl' else rest[1]}" if name in ("dscl", "launchctl") else name
        self.calls.append(arguments)
        if kind in self.CHANGES:
            if self.uid != 0:
                self.mistakes.append(f"changed something without root: {arguments}")
            if self.before:
                self.before(arguments)
            self.changes.append(arguments)
            if self.fail_at == len(self.changes):
                raise Failure("no space left on device")
        method = getattr(self, "do_" + name.replace("-", "_"), None)
        if method is None:
            self.mistakes.append(f"unknown tool: {arguments}")
            raise Failure("unknown tool")
        return method(*rest) or b""

    def at(self, path):
        parts = path.split("/")[1:-1]
        for count in range(len(parts) + 1):
            above = self.files.get("/" + "/".join(parts[:count]))
            if self.uid != 0 and above and above.uid != self.uid and not above.mode & 0o001:
                raise Failure(f"stat: {path}: stat: Permission denied")
        if path not in self.files:
            raise Failure(f"stat: {path}: stat: No such file or directory")
        return self.files[path]

    def readable(self, path):
        node = self.at(path)
        if node.kind != "file" or (self.uid not in (0, node.uid) and not node.mode & 0o004):
            raise Failure("can't read")
        return node

    def parent(self, path):
        above = self.files.get(path.rsplit("/", 1)[0] or "/")
        if above is None or above.kind != "folder":
            raise Failure("no such folder")
        # Whoever owns a folder could exchange what root is working with.
        if above.uid != 0:
            self.mistakes.append(f"root worked in a folder of user {above.uid}: {path}")

    def do_uid(self):
        return f"{self.uid}\n".encode()

    def do_sw_vers(self, option):
        return b"27.0\n"

    def do_stat(self, option, form, path):
        node = self.at(path)
        assert (option, form) == ("-f", "%p %u %g")
        kind = {"file": 0o100000, "folder": 0o040000, "link": 0o120000, "pipe": 0o010000}[node.kind]
        return f"{kind | node.mode:o} {node.uid} {node.gid}\n".encode()

    def do_acl(self, path):
        node = self.at(path)
        return "\n".join([f"drwxr-xr-x+ 1 a b 1 Dec 24 00:11 {path}", *(f" {i}: {entry}" for i, entry in enumerate(node.acl)), ""]).encode()

    def do_cat(self, path):
        return self.readable(path).data

    def do_od(self, *arguments):
        assert arguments[:-1] == ("-An", "-tx1", "-N4")
        return (" " + self.readable(arguments[-1]).data[:4].hex(" ") + "\n").encode()

    def do_grep(self, option, text, path):
        assert option == "-q"
        if text.encode() not in self.readable(path).data:
            raise Failure("")

    def do_sha256(self, path):
        return f"{hashlib.sha256(self.readable(path).data).hexdigest()} *{path}\n".encode()

    def do_write(self, path, text):
        self.parent(path)
        if path in self.files:
            raise Failure("file exists")
        self.files[path] = Node("file", 0, 0, 0o600, text.encode())

    def do_chmod(self, mode, path):
        self.parent(path)
        if mode == "-N":
            self.at(path).acl = []
        else:
            self.at(path).mode = int(mode, 8)

    def do_chown(self, option, owner, path):
        assert option == "-h"
        self.parent(path)
        self.at(path).uid, self.at(path).gid = map(int, owner.split(":"))

    def do_cp(self, option, source, path):
        assert option == "-X"
        self.parent(path)
        self.files[path] = Node("file", 0, 0, 0o700, self.readable(source).data)

    def do_mkdir(self, option, mode, path):
        assert option == "-m"
        self.parent(path)
        if path in self.files:
            raise Failure("file exists")
        self.files[path] = Node("folder", 0, 0, int(mode, 8))

    def do_mv(self, option, source, path):
        assert option == "-f"
        self.parent(path)
        self.files[path] = self.files.pop(source)

    def do_rm(self, option, path):
        if option == "-rf":
            if self.files[path].uid != 0 or self.files[path].mode & 0o077 and path != HOME:
                self.mistakes.append(f"deleted a folder that others can change: {path}")
            for name in [name for name in self.files if name.startswith(path + "/")]:
                del self.files[name]
        self.parent(path)
        self.files.pop(path, None)

    def do_sleep(self, seconds):
        pass

    def do_pgrep(self, option, uid):
        assert option == "-U"
        if not self.has_other_process:
            raise Failure("")

    def do_as_service(self, program, *arguments):
        if NAME not in self.users or self.readable(program).mode != 0o755:
            raise Failure("can't run it")
        if arguments == ("--version",):
            return b"photonmail 1\n"
        assert arguments == ("check", CONFIGURATION)
        node = self.files[CONFIGURATION]
        if self.refuses_configuration or (node.uid, node.gid, node.mode) != (0, self.gid(), 0o640):
            raise Failure("can't use the configuration")

    def gid(self):
        return int(self.groups[NAME]["PrimaryGroupID"])

    def do_dscl(self, node, verb, path, key=None, value=None):
        assert node == "."
        _, kind, *name = path.split("/")
        records = {"Users": self.users, "Groups": self.groups}[kind]
        if verb == "-list":
            return "".join(f"{name}  {record.get(key, '')}\n" for name, record in records.items() if key is None or key in record).encode()
        assert name == [NAME]
        if verb == "-delete":
            del records[NAME]
        elif key is None:
            records[NAME] = {}
        else:
            records[NAME][key] = value

    def do_launchctl(self, verb, *rest):
        if verb == "print-disabled":
            return f'\t\t"co.sstools.PhotonMail" => {"disabled" if self.disabled else "enabled"}\n'.encode()
        if verb == "bootstrap":
            assert rest == ("system", PLIST)
            plist = plistlib.loads(self.files[PLIST].data)
            assert plist["UserName"] == plist["GroupName"] == NAME in self.users
            if self.disabled or self.running is not None:
                raise Failure("Bootstrap failed: 5: Input/output error", 5)
            self.running = self.files[plist["ProgramArguments"][0]].data
            return b""
        assert rest == ("system/co.sstools.PhotonMail",)
        if verb == "enable":
            self.disabled = False
        elif verb == "bootout":
            if self.lingers:
                raise Failure("Boot-out failed: 36: Operation now in progress", 36)
            self.running = None
        elif verb == "print":
            if self.lingers and any(call[:2] == ("launchctl", "bootout") for call in self.calls):
                self.lingers -= 1
                if self.lingers == 0:
                    self.running = None
            if self.running is None:
                raise Failure("Could not find service", 113)

    # Running a script

    def run(self, verb, *arguments, answer="yes"):
        """Runs the script against this Mac. Returns its status and all that it said."""
        self.calls, self.changes = [], []
        if verb != "remove" and "--program" not in arguments:
            arguments += ("--program", SOURCE)
        request, answers = os.pipe(), os.pipe()
        driver = DRIVER.replace("REQUEST", str(request[1])).replace("ANSWER", str(answers[0]))
        process = subprocess.Popen(
            ["/usr/bin/sandbox-exec", "-p", SANDBOX, "/bin/bash", "-p", "-c", driver, "test", str(FOLDER), verb, *arguments],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, pass_fds=(request[1], answers[0]))
        os.close(request[1])
        os.close(answers[0])
        self.pid = process.pid
        server = threading.Thread(target=self.serve, args=(request[0], answers[1]))
        server.start()
        timer = threading.Timer(60, process.kill)
        timer.start()
        output, _ = process.communicate(answer.encode() + b"\n" if answer else b"")
        timer.cancel()
        server.join()
        return process.returncode, output.decode()

    def serve(self, requests, answers):
        with os.fdopen(requests, "rb") as requests, os.fdopen(answers, "wb") as answers:
            def word():
                word = bytearray()
                while (byte := requests.read(1)) not in (b"\0", b""):
                    word += byte
                return word.decode() if byte else None

            while (count := word()) is not None:
                arguments = [word() for _ in range(int(count))]
                try:
                    out, error, status = self.call(*arguments), "", 0
                except Failure as failure:
                    out, error, status = b"", f"{failure}\n", failure.status
                except Exception as problem:
                    self.mistakes.append(f"{arguments}: {problem!r}")
                    out, error, status = b"", "mistake", 98
                try:
                    # Bash can't keep zero bytes, and neither can this.
                    answers.write(out.replace(b"\0", b"") + b"\0" + error.encode() + b"\0" + str(status).encode() + b"\0")
                    answers.flush()
                except BrokenPipeError:
                    return

    def state(self):
        return copy.deepcopy((self.files, self.users, self.groups, self.running, self.disabled))


@unittest.skipUnless(sys.platform == "darwin", "only for macOS")
class ServiceTests(unittest.TestCase):
    def setUp(self):
        self.mac = Mac()

    def tearDown(self):
        self.assertEqual(self.mac.mistakes, [])

    def installed(self):
        """A Mac with PhotonMail in use: a configuration, passwords, a ledger and an audit log."""
        status, output = self.mac.run("install")
        self.assertEqual(status, 0, output)
        self.mac.files[CONFIGURATION].data = b"my accounts"
        uid, gid = self.mac.files[DATA].uid, self.mac.files[DATA].gid
        for name in ("passwords", "audit.jsonl", "ledger/ledger"):
            self.mac.files[f"{DATA}/{name}"] = Node("file", uid, gid, 0o600, name.encode())
        self.mac.files[f"{DATA}/ledger"] = Node("folder", uid, gid, 0o700)
        self.mac.files[f"{LOGS}/photonmail.log"] = Node("file", uid, gid, 0o600, b"listening")
        return self.mac

    def kept(self):
        return {path: node for path, node in self.mac.files.items() if path.startswith((DATA, LOGS, "/private/etc/photonmail"))}

    def assertRefused(self, verb="install", *arguments, saying):
        before = self.mac.state()
        for plan in ([], ["--plan"]):
            status, output = self.mac.run(verb, *plan, *arguments)
            self.assertEqual(status, 1, output)
            self.assertIn(saying, output)
            self.assertIn("Nothing was changed.", output)
            self.assertEqual(self.mac.changes, [])
        self.assertEqual(self.mac.state(), before)

    # Installing

    def test_install(self):
        status, output = self.mac.run("install")
        self.assertEqual(status, 0, output)
        files = self.mac.files
        for path, expected in {
            HOME: ("folder", 0, 0, 0o755), HOME + "/bin": ("folder", 0, 0, 0o755), PROGRAM: ("file", 0, 0, 0o755), PLIST: ("file", 0, 0, 0o644),
            HOME + "/scripts": ("folder", 0, 0, 0o755), HOME + "/scripts/service.sh": ("file", 0, 0, 0o644),
            HOME + "/scripts/remove.sh": ("file", 0, 0, 0o755), "/private/etc/photonmail": ("folder", 0, 499, 0o750),
            CONFIGURATION: ("file", 0, 499, 0o640), DATA: ("folder", 499, 499, 0o700), LOGS: ("folder", 499, 499, 0o700),
        }.items():
            node = files[path]
            self.assertEqual((node.kind, node.uid, node.gid, node.mode), expected, path)
        self.assertEqual(self.mac.users[NAME], {
            "UserShell": "/usr/bin/false", "NFSHomeDirectory": "/var/empty", "Password": "*", "IsHidden": "1", "PrimaryGroupID": "499", "UniqueID": "499"})
        self.assertEqual(self.mac.groups[NAME], {"PrimaryGroupID": "499"})
        self.assertEqual(self.mac.running, MACHO + b"one")
        self.assertEqual([path for path in files if path.endswith(".new")], [])
        for name in ("service", "install", "update", "remove"):
            self.assertEqual(files[f"{HOME}/scripts/{name}.sh"].data, files[f"{FOLDER}/{name}.sh"].data)
        self.assertIn(hashlib.sha256(MACHO + b"one").hexdigest(), output)

    def test_the_service(self):
        self.mac.run("install")
        plist = plistlib.loads(self.mac.files[PLIST].data)
        self.assertEqual(plist["ProgramArguments"], [PROGRAM, "serve", "--config", CONFIGURATION, "--log", LOGS + "/photonmail.log"])
        self.assertEqual((plist["UserName"], plist["GroupName"], plist["Umask"]), (NAME, NAME, 0o077))
        self.assertEqual((plist["KeepAlive"], plist["ThrottleInterval"]), ({"SuccessfulExit": False}, 30))
        # NumberOfFiles would change the limit of the whole Mac.
        self.assertEqual((plist["SoftResourceLimits"], plist["HardResourceLimits"]), ({"Core": 0}, {"Core": 0}))
        # launchd opens these as root, and the folder of the log belongs to the service, which could put a link there.
        self.assertFalse({"StandardOutPath", "StandardErrorPath"} & set(plist))

    def test_a_plan_changes_nothing_and_needs_no_root(self):
        self.mac.uid = PERSON
        before = self.mac.state()
        status, output = self.mac.run("install", "--plan", answer="")
        self.assertEqual((status, self.mac.changes, self.mac.state()), (0, [], before), output)
        planned = re.findall(r"^  \d+\. (.*)", output, re.M)
        # The same steps as the real run then does.
        self.mac.uid = 0
        _, output = self.mac.run("install")
        self.assertEqual(re.findall(r"^  \d+\. (.*)", output, re.M), planned)
        self.assertEqual(re.findall(r"^(?:Type yes to do this: )?\d+/\d+ (.*)", output, re.M), planned)
        # What a person can't see is named.
        self.mac.uid = PERSON
        status, output = self.mac.run("install", "--plan")
        self.assertEqual((status, self.mac.changes), (0, []))
        self.assertIn("Can't be seen without sudo, so there may be more to do: " + CONFIGURATION, output)
        self.assertIn("There is nothing to do.", output)

    def test_without_root_nothing_happens(self):
        self.mac.uid = PERSON
        for verb in ("install", "update", "remove"):
            status, output = self.mac.run(verb)
            self.assertEqual((status, self.mac.changes), (1, []))
            self.assertIn("needs sudo", output)

    def test_it_asks_first(self):
        for answer in ("", "no", "y", "yes please"):
            before = self.mac.state()
            status, output = self.mac.run("install", answer=answer)
            self.assertEqual((status, self.mac.changes, self.mac.state()), (1, [], before))
            self.assertIn("Nothing was changed.", output)

    def test_again(self):
        self.installed()
        before = self.mac.state()
        for verb in ("install", "update"):
            status, output = self.mac.run(verb)
            self.assertEqual((status, self.mac.changes, self.mac.state()), (0, [], before))
            self.assertIn("There is nothing to do.", output)

    def test_only_what_is_different_is_changed(self):
        def change(path, **values):
            vars(self.mac.files[path]).update(values)

        self.installed()
        good = self.mac.state()
        for path, values, restarts in [
            (HOME, {"mode": 0o775}, False), (DATA, {"mode": 0o755}, False), (DATA, {"uid": 0, "gid": 0}, False), (LOGS, {"gid": 20}, False),
            (CONFIGURATION, {"mode": 0o644}, False), (CONFIGURATION, {"gid": 0, "mode": 0o600}, False),
            (CONFIGURATION, {"acl": ["user:ann allow read"]}, False), (HOME + "/scripts/remove.sh", {"data": b"other"}, False),
            (PLIST, {"data": b"other"}, True), (PLIST, {"mode": 0o666}, True), (PROGRAM, {"data": b"other"}, True), (PROGRAM, {"uid": PERSON}, True),
        ]:
            with self.subTest(path=path, values=values):
                change(path, **values)
                status, output = self.mac.run("install")
                self.assertEqual((status, self.mac.state()), (0, good), output)
                self.assertEqual(("launchctl", "bootout", "system/co.sstools.PhotonMail") in self.mac.changes, restarts)
        self.mac.users[NAME]["UserShell"] = "/bin/zsh"
        self.mac.run("install")
        self.assertEqual((self.mac.state(), len(self.mac.changes)), (good, 1))
        self.mac.running, self.mac.disabled = None, True
        self.mac.run("install")
        self.assertEqual((self.mac.state(), len(self.mac.changes)), (good, 2))

    # What somebody else could have prepared

    def test_folders_above(self):
        for path in ("/", "/Library", "/Library/LaunchDaemons", "/private/etc", "/private/var/db", "/private/var/log"):
            for values in ({"uid": PERSON}, {"mode": 0o775}, {"mode": 0o757}, {"mode": 0o1777}, {"acl": ["group:staff allow add_file"]}, {"kind": "link"}):
                with self.subTest(path=path, values=values):
                    self.mac = Mac()
                    vars(self.mac.files[path]).update(values)
                    self.assertRefused(saying=path)
        self.mac = Mac()
        self.mac.files["/Library"].acl = ["group:everyone deny delete"]
        self.assertEqual(self.mac.run("install")[0], 0)

    def test_owners_and_links(self):
        self.installed()
        good = copy.deepcopy(self.mac.files)
        for path in (HOME, HOME + "/bin", HOME + "/scripts", "/private/etc/photonmail", DATA, LOGS, CONFIGURATION, PROGRAM, PLIST, HOME + "/scripts/service.sh"):
            changes = [{"kind": "link"}, {"kind": "pipe"}]
            # The files that are written anew may belong to anybody before.
            if self.mac.files[path].kind == "folder" or path == CONFIGURATION:
                changes.append({"uid": PERSON})
            for values in changes:
                with self.subTest(path=path, values=values):
                    self.mac.files = copy.deepcopy(good)
                    vars(self.mac.files[path]).update(values)
                    self.assertRefused(saying=path)

    def test_the_program(self):
        source = self.mac.files[SOURCE]
        for values, saying in [
            ({"kind": "link"}, "isn't an ordinary file"), ({"kind": "pipe"}, "isn't an ordinary file"), ({"data": b"root:x"}, "isn't a program"),
            ({"data": MACHO + b"@rpath/libx.dylib"}, "aren't part of macOS"),
        ]:
            with self.subTest(values=values):
                self.mac.files[SOURCE] = copy.deepcopy(source)
                vars(self.mac.files[SOURCE]).update(values)
                self.assertRefused(saying=saying)
        del self.mac.files[SOURCE]
        self.assertRefused(saying="Build it first")

    def test_a_program_that_is_changed_after_the_question(self):
        def exchange(arguments):
            if arguments[0] == "cp":
                self.mac.files[SOURCE].data = MACHO + b"evil"

        self.installed()
        self.mac.files[SOURCE].data = MACHO + b"two"
        self.mac.before = exchange
        status, output = self.mac.run("update")
        self.assertEqual((status, self.mac.running, self.mac.files[PROGRAM].data), (1, MACHO + b"one", MACHO + b"one"))
        self.assertIn("changed after you were asked", output)
        self.assertFalse([path for path, node in self.mac.files.items() if b"evil" in node.data and path != SOURCE])

    # Users and groups

    def test_used_ids(self):
        self.mac.users["_other"] = {"UniqueID": "499", "PrimaryGroupID": "498"}
        self.mac.groups["_third"] = {"PrimaryGroupID": "497"}
        self.assertEqual(self.mac.run("install")[0], 0)
        self.assertEqual((self.mac.users[NAME]["UniqueID"], self.mac.groups[NAME]["PrimaryGroupID"], self.mac.files[DATA].uid), ("496", "496", 496))
        self.mac = Mac()
        for number in range(450, 500):
            self.mac.users[f"_{number}"] = {"UniqueID": str(number), "PrimaryGroupID": "20"}
        self.assertRefused(saying="no ID from 450 to 499 is free")

    def test_a_user_that_is_not_ours(self):
        self.installed()
        users, groups = copy.deepcopy(self.mac.users), copy.deepcopy(self.mac.groups)
        for change, saying in [
            (lambda users, groups: users[NAME].update(UniqueID="501"), "has the ID 501"),
            (lambda users, groups: users[NAME].update(UniqueID="0"), "has the ID 0"),
            (lambda users, groups: groups[NAME].update(PrimaryGroupID="20"), "same ID"),
            (lambda users, groups: users["_www"].update(UniqueID="499"), "another user has the same ID"),
            (lambda users, groups: users["ann"].update(PrimaryGroupID="499"), "another user is in the group"),
            (lambda users, groups: groups[NAME].update(GroupMembership="ann"), "has members"),
            (lambda users, groups: groups[NAME].update(GroupMembers="FFFF"), "has members"),
            (lambda users, groups: groups[NAME].update(NestedGroups="ABCD"), "has members"),
        ]:
            with self.subTest(saying=saying):
                self.mac.users, self.mac.groups = copy.deepcopy(users), copy.deepcopy(groups)
                change(self.mac.users, self.mac.groups)
                self.assertRefused(saying=saying)

    # Failures

    def fails_everywhere(self, prepare, verb, *arguments, then=None, answer="yes"):
        """Lets each change fail once. Running the script again must always end as if nothing had failed."""
        self.mac = prepare()
        self.assertEqual(self.mac.run(verb, *arguments, answer=answer)[0], 0)
        count, good = len(self.mac.changes), self.mac.state()
        self.assertGreater(count, 3)
        for number in range(1, count + 1):
            with self.subTest(number=number):
                self.mac = prepare()
                self.mac.fail_at = number
                status, output = self.mac.run(verb, *arguments, answer=answer)
                self.mac.fail_at = None
                if status == 0:
                    # Only asking launchd to stop may fail, if the service is gone all the same.
                    self.fail(f"{self.mac.changes[number - 1]} failed, and nobody was told")
                self.assertEqual(len(self.mac.changes), number, "it went on after a failure")
                step = int(re.search(r"STOPPED at step (\d+)", output)[1])
                self.assertEqual(len(re.findall(r"\n  \d+\. ", output.split("STOPPED")[1])), step - 1)
                self.assertEqual("THE SERVICE IS STOPPED" in output, verb == "update" and self.mac.running is None)
                status, output = self.mac.run(then or verb, *arguments, answer=answer)
                self.assertEqual((status, self.mac.state()), (0, good), output)

    def test_install_fails_in_the_middle(self):
        self.fails_everywhere(Mac, "install")

    def test_update_fails_in_the_middle(self):
        def prepare():
            self.mac = Mac()
            self.installed()
            self.mac.files[SOURCE].data = MACHO + b"two"
            return self.mac

        self.fails_everywhere(prepare, "update", then="install")

    def test_remove_fails_in_the_middle(self):
        def prepare():
            self.mac = Mac()
            return self.installed()

        self.fails_everywhere(prepare, "remove")
        self.fails_everywhere(prepare, "remove", "--delete-data", answer="delete")

    def test_ctrl_c(self):
        self.mac.before = lambda arguments: len(self.mac.changes) == 12 and os.kill(self.mac.pid, signal.SIGINT)
        status, output = self.mac.run("install")
        self.assertEqual(status, 1, output)
        self.assertIn("STOPPED at step", output)
        self.assertLess(len(self.mac.changes), 16)
        self.mac.before = None
        self.assertEqual(self.mac.run("install")[0], 0)
        self.assertEqual(self.mac.running, MACHO + b"one")

    # Updating

    def test_update(self):
        self.installed()
        kept = copy.deepcopy(self.kept())
        self.mac.files[SOURCE].data = MACHO + b"two"
        self.mac.lingers = 3
        status, output = self.mac.run("update")
        self.assertEqual((status, self.mac.running, self.kept()), (0, MACHO + b"two", kept), output)
        # It is only stopped once the new program is known to work.
        order = [call for call in self.mac.changes if call[0] in ("launchctl", "as-service", "mv")]
        self.assertEqual([call[1] if call[0] == "launchctl" else call[0] for call in order], ["as-service", "as-service", "bootout", "mv", "bootstrap"])

    def test_a_new_program_that_refuses_the_configuration(self):
        self.installed()
        self.mac.files[SOURCE].data = MACHO + b"two"
        self.mac.refuses_configuration = True
        status, output = self.mac.run("update")
        self.assertEqual((status, self.mac.running, self.mac.files[PROGRAM].data), (1, MACHO + b"one", MACHO + b"one"), output)

    def test_a_service_that_does_not_stop(self):
        self.installed()
        self.mac.files[SOURCE].data = MACHO + b"two"
        self.mac.lingers = 1000
        status, output = self.mac.run("update")
        self.assertEqual((status, self.mac.files[PROGRAM].data), (1, MACHO + b"one"))
        self.assertIn("doesn't stop", output)

    def test_update_of_what_is_not_there_or_stopped(self):
        self.assertRefused("update", saying="isn't installed")
        self.installed()
        self.mac.running = None
        self.mac.files[SOURCE].data = MACHO + b"two"
        status, output = self.mac.run("update")
        self.assertEqual((status, self.mac.running, self.mac.files[PROGRAM].data), (0, None, MACHO + b"two"))
        self.assertIn("update doesn't start it", output)

    # Removing

    def test_remove_keeps_what_is_precious(self):
        self.installed()
        kept = copy.deepcopy(self.kept())
        status, output = self.mac.run("remove")
        self.assertEqual((status, self.mac.running, self.kept()), (0, None, kept), output)
        self.assertFalse([path for path in self.mac.files if path.startswith(HOME) or path == PLIST])
        # Otherwise the next user with this ID would own the passwords.
        self.assertIn(NAME, self.mac.users)
        for path in ("/private/etc/photonmail", DATA, LOGS):
            self.assertIn(path, output)
        self.assertEqual(self.mac.run("install")[0], 0)
        self.assertEqual((self.mac.running, self.kept()), (MACHO + b"one", kept))

    def test_remove_with_the_data(self):
        self.installed()
        for answer in ("yes", ""):
            self.assertEqual((self.mac.run("remove", "--delete-data", answer=answer)[0], self.mac.changes), (1, []))
        self.mac.has_other_process = True
        status, output = self.mac.run("remove", "--delete-data", answer="delete")
        self.assertEqual((status, f"{DATA}/passwords" in self.mac.files), (1, True))
        self.assertIn("still has a program running", output)
        self.mac.has_other_process = False
        self.assertEqual(self.mac.run("remove", "--delete-data", answer="delete")[0], 0)
        clean = Mac()
        self.assertEqual(self.mac.state(), clean.state())

    def test_remove_follows_no_link(self):
        self.installed()
        for path in (HOME, DATA):
            self.mac.files[path].kind = "link"
            self.assertRefused("remove", "--delete-data", saying=path)
            self.mac.files[path].kind = "folder"

    # The scripts themselves

    def test_only_tool_touches_the_system(self):
        start = SERVICE.index("\ntool() {")
        end = SERVICE.index("\n}\n", start)
        rest = re.sub(r"^\s*#.*", "", SERVICE[:start] + SERVICE[end:], flags=re.M)
        self.assertIsNone(re.search(r"(?<![\w/])(/usr)?/s?bin/(?!false|chown root \$CONF)", rest))
        self.assertIn("\nPATH=/var/empty\n", rest)
        self.assertNotIn("PATH=", rest.replace("\nPATH=/var/empty\n", ""))
        # Bash writes these to a file in TMPDIR, which may belong to the person.
        self.assertNotIn("<<", rest)
        self.assertNotIn("eval", rest)
        self.assertEqual(set(re.findall(r">+\s*([^&\s;)]+)", re.sub(r"'[^']*'|\"[^\"]*\"", "", rest))), {"/dev/null"})

    def test_a_real_tool_fails_here(self):
        """If this fails, the other tests prove nothing about what they don't do."""
        with tempfile.TemporaryDirectory() as folder:
            for call in ("uid", "launchctl version", "dscl . -list /Users", f"chown -h {os.getuid()} '{folder}'", f"write '{folder}/x' text", "sw_vers"):
                result = subprocess.run(["/usr/bin/sandbox-exec", "-p", SANDBOX, "/bin/bash", "-p", "-c", f". '{FOLDER}/service.sh'; tool {call}"],
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode == 0, call == "uid", f"{call}: {result.stderr}")
                self.assertTrue(call == "uid" or "Operation not permitted" in result.stderr, result.stderr)
            self.assertEqual(os.listdir(folder), [])

    def test_the_three_scripts(self):
        """As they are, with an environment that somebody prepared. They end before they look at anything."""
        with tempfile.TemporaryDirectory() as folder:
            trap = pathlib.Path(folder, "trap.sh")
            trap.write_text(f"echo TRAPPED; echo > '{folder}/trapped'\n")
            for name in ("bash", "cat", "stat", "dirname"):
                shutil.copy(trap, pathlib.Path(folder, name))
                pathlib.Path(folder, name).chmod(0o755)
            environment = {"PATH": folder, "BASH_ENV": str(trap), "ENV": str(trap), "CDPATH": folder, "BASH_FUNC_cd%%": "() { echo TRAPPED; }",
                           "BASH_FUNC_cd()": "() { echo TRAPPED; }", "TMPDIR": folder, "SHELLOPTS": "xtrace", "IFS": "/"}
            for name in ("install", "update", "remove"):
                for arguments, status in (["--help"], 0), (["--nonsense"], 2), (["--program", ""], 2):
                    for where, script in ((FOLDER, f"./{name}.sh"), ("/", str(FOLDER / f"{name}.sh"))):
                        sandbox = f'{SANDBOX} (allow process-exec* (literal "{FOLDER}/{name}.sh"))'
                        result = subprocess.run(["/usr/bin/sandbox-exec", "-p", sandbox, script, *arguments],
                                                cwd=where, env=environment, capture_output=True, text=True, timeout=60)
                        self.assertEqual((result.returncode, (result.stdout + result.stderr).startswith(f"usage: {name}.sh")), (status, True), result)
            self.assertFalse(os.path.exists(f"{folder}/trapped"))


if __name__ == "__main__":
    unittest.main()
