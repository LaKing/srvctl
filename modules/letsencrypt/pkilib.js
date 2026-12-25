/*
 * srvctl letsencrypt module — pkilib.js
 *
 * Lives in the module root, not libs/: commonlib.sh sources every file under
 * every module's libs directory as a bash library, and this file is Node.
 *
 * Container /etc/pki/tls writes for letsencrypt_deploy, the wildcard deploy
 * in acmerun.js (deployRootfs) and the legacy sweep that letsencrypt.js runs
 * over every container rootfs, and the /etc/pki/{tls,dovecot} mail
 * certificate pairs of modules/postfix/mailcert.js (deliverPair). Kept free of
 * datastore and environment access so modules/letsencrypt/selftest/
 * pki.test.sh can drive it against a fixture root.
 *
 * Key material reaching a container lives only in private/localhost.key
 * (0600); certs/localhost.crt, certs/<domain>.pem and certs/localhost.pem
 * carry the fullchain only. Earlier versions wrote the key+fullchain bundle
 * into both certs/*.pem files with no mode; the sweep strips the key from
 * them and narrows a wide localhost.key.
 *
 * Everything below <srv>/<C>/rootfs is controlled by the container root, so
 * nothing here resolves a path through it. Each directory (etc, pki,
 * tls or dovecot, private, certs) is opened by fd from its parent's fd with O_NOFOLLOW, and
 * files are reached as /proc/self/fd/<dir fd>/<name> — Node has no openat;
 * that is its equivalent. A directory renamed or replaced by a symlink after
 * it was opened therefore cannot redirect a read, write, chown or chmod
 * outside the rootfs; the swap is still reported. Files: lstat rejects a
 * non-regular target before it is opened, O_NOFOLLOW|O_NONBLOCK keeps a
 * symlink or FIFO swapped in afterwards from being followed or blocking, and
 * fstat must still see the same regular file before any I/O, all through
 * the fd.
 */

const fs = require("fs");
const path = require("path");

const C = fs.constants;
const NB = C.O_NOFOLLOW | C.O_NONBLOCK | C.O_NOCTTY;
const DIR = C.O_RDONLY | C.O_DIRECTORY | NB;
const KEY = /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]+?-----END [A-Z ]*PRIVATE KEY-----\n?/g;

function failure(code, file) {
    var error = new Error(code + ": " + file);
    error.code = code;
    return error;
}

// name inside the directory open at dirFd, never resolved through a path
function at(dirFd, name) {
    return "/proc/self/fd/" + dirFd + "/" + name;
}

// fd of the regular file at file, opened with flags; throws ENOENT when it
// does not exist and ENOTREG / ELOOP / ENXIO for anything else.
function openRegular(file, flags) {
    var st = fs.lstatSync(file);
    if (!st.isFile()) throw failure("ENOTREG", file);
    var fd = fs.openSync(file, flags | NB);
    var now = fs.fstatSync(fd);
    if (!now.isFile() || now.dev !== st.dev || now.ino !== st.ino) {
        fs.closeSync(fd);
        throw failure("ENOTREG", file);
    }
    return fd;
}

// Write data to file in place (inode and owner kept) and end at mode, set by
// an explicit fchmod before the data goes in — a creation mode alone would
// not narrow an existing file. owner: optional { uid, gid }.
function writeFile(file, data, mode, owner) {
    var fd;
    try {
        fd = openRegular(file, C.O_WRONLY);
    } catch (error) {
        if (error.code !== "ENOENT") throw error;
        fd = fs.openSync(file, C.O_WRONLY | C.O_CREAT | C.O_EXCL | NB, mode);
        if (!fs.fstatSync(fd).isFile()) {
            fs.closeSync(fd);
            throw failure("ENOTREG", file);
        }
    }
    try {
        if (owner) fs.fchownSync(fd, owner.uid, owner.gid);
        fs.fchmodSync(fd, mode);
        fs.ftruncateSync(fd, 0);
        fs.writeSync(fd, data, 0);
    } finally {
        fs.closeSync(fd);
    }
}

// Open <srvRoot>/<name>/rootfs/etc/pki/<tree>/{private,certs} component by
// component; tree is "tls" (default) or "dovecot". With service set, the
// container must also have a directory etc/<service> (its package is
// installed), checked through the etc fd. Returns null when the container
// has no such tree (ENOENT), throws ELOOP/ENOTDIR when a component is a
// symlink or not a directory. Nothing is ever created. pki.owner is the
// owner of the rootfs directory — the uid base systemd-nspawn maps to the
// container's root — or null when that is host root (no uid shift).
// The caller must close() the result.
function openPki(srvRoot, name, tree, service) {
    tree = tree || "tls";
    if (!name || name.indexOf("/") >= 0 || name === "." || name === "..") return null;
    if (tree !== "tls" && tree !== "dovecot") return null;
    var fds = [];
    function step(parent, comp) {
        var fd = fs.openSync(parent === null ? comp : at(parent, comp), DIR);
        fds.push(fd);
        return fd;
    }
    var fd, owner;
    var dir = path.join(srvRoot, name, "rootfs/etc/pki", tree);
    try {
        // host side: anything that is not a <srv>/<C>/rootfs directory is not a container
        fd = step(null, path.join(srvRoot, name, "rootfs"));
        owner = dirOwner(fd);
    } catch (error) {
        fds.forEach(function (f) {
            fs.closeSync(f);
        });
        return null;
    }
    try {
        fd = step(fd, "etc");
        if (service && !fs.lstatSync(at(fd, service)).isDirectory()) throw failure("ENOENT", service);
        ["pki", tree].forEach(function (comp) {
            fd = step(fd, comp);
        });
        var pki = { path: dir, owner: owner, private: step(fd, "private"), certs: step(fd, "certs") };
        pki.close = function () {
            fds.forEach(function (f) {
                fs.closeSync(f);
            });
        };
        return pki;
    } catch (error) {
        fds.forEach(function (f) {
            fs.closeSync(f);
        });
        if (error.code === "ENOENT") return null;
        error.file = dir;
        throw error;
    }
}

// Throws EMOVED when <pki.path>/<dir> no longer names the directory open in
// pki[dir]: it was renamed or replaced after openPki (nothing was done
// outside the rootfs, but the caller should know).
function checkBound(pki, dir) {
    var file = path.join(pki.path, dir);
    var now = fs.fstatSync(pki[dir]);
    var st;
    try {
        st = fs.lstatSync(file);
    } catch (error) {
        throw failure("EMOVED", file);
    }
    if (!st.isDirectory() || st.dev !== now.dev || st.ino !== now.ino) throw failure("EMOVED", file);
}

// The container root's shifted uid/gid, taken from the open directory; none
// when it is owned by host root (no uid shift).
function dirOwner(dirFd) {
    var st = fs.fstatSync(dirFd);
    return st.uid !== 0 ? { uid: st.uid, gid: st.gid } : null;
}

// Text of <rootfs>/etc/pki/tls/<dir>/<file>, read through the directory fd
// openPki holds; null when the tree or the file does not exist. Throws
// ELOOP/ENOTDIR for a symlinked or non-directory component and ENOTREG for
// anything but a regular file (a FIFO is never opened blocking).
function readContainerFile(srvRoot, domain, dir, file) {
    var pki = openPki(srvRoot, domain);
    if (!pki) return null;
    try {
        var fd = openRegular(at(pki[dir], file), C.O_RDONLY);
        try {
            return fs.readFileSync(fd, "utf8");
        } finally {
            fs.closeSync(fd);
        }
    } catch (error) {
        if (error.code === "ENOENT") return null;
        error.file = path.join(pki.path, dir, file);
        throw error;
    } finally {
        pki.close();
    }
}

// Deploy privkey/fullchain into /srv/<domain>/rootfs/etc/pki/tls. Never
// throws: per-file failures are returned. The key goes first; if it cannot
// be written no certs file is touched, so the container keeps a matching
// key/certificate pair.
function deployContainer(srvRoot, domain, privkey, fullchain) {
    var result = { deployed: false, errors: [] };
    function fail(file, error) {
        result.errors.push({ file: error.file || file, error: error.code || error.message });
    }
    var pki;
    try {
        pki = openPki(srvRoot, domain);
    } catch (error) {
        fail(path.join(srvRoot, domain), error);
        return result;
    }
    if (!pki) return result;

    try {
        var key = path.join(pki.path, "private/localhost.key");
        try {
            writeFile(at(pki.private, "localhost.key"), privkey, 0o600, dirOwner(pki.private));
            checkBound(pki, "private");
        } catch (error) {
            fail(key, error);
            return result;
        }

        var owner = dirOwner(pki.certs);
        ["localhost.crt", domain + ".pem", "localhost.pem"].forEach(function (name) {
            try {
                writeFile(at(pki.certs, name), fullchain, 0o644, owner);
            } catch (error) {
                fail(path.join(pki.path, "certs", name), error);
            }
        });
        try {
            checkBound(pki, "certs");
        } catch (error) {
            fail(null, error);
        }
        result.deployed = result.errors.length === 0;
        return result;
    } finally {
        pki.close();
    }
}

// Deliver one key/certificate pair into a container's pki tree:
// target = { tree: "tls"|"dovecot", service, key: <name in private/>,
// cert: <name in certs/> }. decide({ key, cert }) gets the current texts
// (null when absent) and returns { key, cert } — the bytes to write, null
// for a file to leave as it is — or null to leave the pair alone. Never
// throws. Returns { state: "absent" (no tree or service) | "kept" |
// "written" | "error", written: [files], errors: [{ file, error }] }. The
// key goes first, 0600, owned by the container's mapped root; if it fails
// the certificate (0644) is not touched.
function deliverPair(srvRoot, name, target, decide) {
    var result = { state: "absent", written: [], errors: [] };
    function fail(file, error) {
        result.state = "error";
        result.errors.push({ file: error.file || file, error: error.code || error.message });
    }
    var pki;
    try {
        pki = openPki(srvRoot, name, target.tree, target.service);
    } catch (error) {
        fail(path.join(srvRoot, name), error);
        return result;
    }
    if (!pki) return result;
    try {
        var files = { key: ["private", target.key], cert: ["certs", target.cert] };
        var current = {};
        try {
            Object.keys(files).forEach(function (k) {
                var file = path.join(pki.path, files[k][0], files[k][1]);
                try {
                    var fd = openRegular(at(pki[files[k][0]], files[k][1]), C.O_RDONLY);
                    try {
                        current[k] = fs.readFileSync(fd, "utf8");
                    } finally {
                        fs.closeSync(fd);
                    }
                } catch (error) {
                    if (error.code !== "ENOENT") {
                        error.file = file;
                        throw error;
                    }
                    current[k] = null;
                }
            });
        } catch (error) {
            fail(null, error);
            return result;
        }
        var want = decide(current);
        result.state = "kept";
        if (!want) return result;
        var steps = [["key", 0o600], ["cert", 0o644]];
        for (var i = 0; i < steps.length; i++) {
            var k = steps[i][0], dir = files[k][0], file = path.join(pki.path, dir, files[k][1]);
            if (want[k] === null || want[k] === undefined) continue;
            try {
                writeFile(at(pki[dir], files[k][1]), want[k], steps[i][1], pki.owner);
                checkBound(pki, dir);
                result.written.push(file);
            } catch (error) {
                fail(file, error);
                return result;
            }
        }
        if (result.written.length) result.state = "written";
        return result;
    } catch (error) {
        fail(path.join(srvRoot, name), error);
        return result;
    } finally {
        pki.close();
    }
}

// Strip private keys from certs/<name>.pem and certs/localhost.pem — only
// those two: postfix.pem, sendmail.pem etc. are legitimate — and narrow a
// wide private/localhost.key to 0600. Writes nothing on a clean container.
function cleanContainer(pki, name) {
    var changes = [];
    function each(dir, file, fn) {
        var shown = path.join(pki.path, dir, file);
        try {
            var action = fn(at(pki[dir], file));
            if (action) changes.push({ file: shown, action: action });
        } catch (error) {
            if (error.code !== "ENOENT") changes.push({ file: shown, action: "error", error: error.code || error.message });
        }
    }

    Array.from(new Set([name + ".pem", "localhost.pem"])).forEach(function (cert) {
        each("certs", cert, function (file) {
            var fd = openRegular(file, C.O_RDWR);
            try {
                var text = fs.readFileSync(fd, "utf8");
                KEY.lastIndex = 0;
                if (!KEY.test(text)) return null;
                fs.ftruncateSync(fd, 0);
                fs.writeSync(fd, text.replace(KEY, ""), 0);
                return "stripped";
            } finally {
                fs.closeSync(fd);
            }
        });
    });

    each("private", "localhost.key", function (file) {
        var fd = openRegular(file, C.O_RDONLY);
        try {
            var st = fs.fstatSync(fd);
            if ((st.mode & 0o777) === 0o600) return null;
            var dir = fs.fstatSync(pki.private);
            if (dir.uid !== 0 && st.uid === 0) fs.fchownSync(fd, dir.uid, dir.gid);
            fs.fchmodSync(fd, 0o600);
            return "narrowed";
        } finally {
            fs.closeSync(fd);
        }
    });

    ["certs", "private"].forEach(function (dir) {
        try {
            checkBound(pki, dir);
        } catch (error) {
            changes.push({ file: path.join(pki.path, dir), action: "error", error: error.code });
        }
    });
    return changes;
}

// cleanContainer over every <srvRoot>/<C> with a pki tree — whether or not
// the container is in the datastore or reaches letsencrypt_deploy. Never
// throws; returns [{ file, action: stripped|narrowed|error, error? }].
function sweepContainers(srvRoot) {
    var names;
    try {
        names = fs.readdirSync(srvRoot);
    } catch (error) {
        return [{ file: srvRoot, action: "error", error: error.code || error.message }];
    }
    var changes = [];
    names.forEach(function (name) {
        var pki = null;
        try {
            pki = openPki(srvRoot, name);
            if (pki) changes = changes.concat(cleanContainer(pki, name));
        } catch (error) {
            changes.push({ file: error.file || path.join(srvRoot, name), action: "error", error: error.code || error.message });
        } finally {
            if (pki) pki.close();
        }
    });
    return changes;
}

module.exports = { writeFile, readContainerFile, deployContainer, deliverPair, sweepContainers };
