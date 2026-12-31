#!/usr/bin/env python3
"""Single status snapshot for the Omarchy 9Router bar widget.

Reads the 9Router dashboard's cookie-authenticated JSON endpoints and prints
one JSON object on stdout describing live model activity:

    {"ok": true, "authenticated": true, "active": [...], "recent": [...]}
    {"ok": true, "authenticated": false}
    {"ok": false, "error": "<short human-readable reason>"}

Authentication:
    The dashboard session lives in a cookie jar under
    ~/.local/state/omarchy/9router/cookies.txt. When ``--password-stdin`` is
    given, a fresh login is attempted first (the password arrives on stdin so
    it never appears in a process list). Otherwise the stored cookies are
    reused; a 401 simply reports ``authenticated: false`` and lets the caller
    decide whether to prompt for a password.

Data sources (first success wins):
    - GET /api/usage/stream  (SSE; first data: event wins, no waiting)
    - GET /api/usage/stats?period=7d
    - GET /api/usage/request-logs
    - GET /api/usage/history

Usage mode (--usage) prints the dashboard's 30-day token totals instead:

    {"ok": true, "authenticated": true, "usage": {
        "period": "30d", "requests": N, "errors": N, "successRate": N,
        "inputTokens": N, "outputTokens": N, "cachedTokens": N,
        "totalTokens": N, "cost": N,
        "models": [{"model": "...", "provider": "...", "requests": N,
                    "inputTokens": N, "outputTokens": N,
                    "cachedTokens": N, "totalTokens": N,
                    "avgSpeed": N, "lastUsed": "..."}]}}

    GET /api/usage/stats?period=30d supplies totalPromptTokens (input),
    totalCompletionTokens (output), totalCachedTokens (cached input, a
    subset of input) and the request/error/cost counters. totalTokens is
    input + output, the same sum the dashboard uses for its chart and daily
    totals; cached tokens are not added on top because they are already
    part of the input count. byModel feeds the per-model breakdown rows,
    sorted by total tokens descending; zero-token (failed-only) rows are
    dropped so the rows sum to the grand total.

Only stdlib is used. Never prints the password.

One-shot mode prints a single snapshot and always exits 0. Stream mode
(--stream) follows the SSE endpoint live, printing each data payload as one
JSON line; it exits 2 on HTTP 401 (session expired), 1 on network/stall
errors, and 0 on a clean stream end or --max-seconds expiry.
"""

import errno
import http.cookiejar
import io
import json
import os
import secrets
import stat
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

TIMEOUT = 12
# Hard ceiling for any single dashboard reply (JSON bodies, error bodies,
# login replies). A compromised or faulty server must not be able to grow
# this process's memory without bound.
MAX_RESPONSE_BYTES = 512 * 1024
# The popup shows token usage over the dashboard's "Last 30 days" period.
USAGE_PERIOD = "30d"
USAGE_PATH = "/api/usage/stats?period=" + USAGE_PERIOD
# Read timeout for the SSE stream: comfortably wider than the server's
# 25s keepalive ping, so quiet periods look like quiet periods, not stalls.
STREAM_TIMEOUT = 45
# Cap collection sizes and text lengths before anything reaches QML state.
MAX_ACTIVE_ENTRIES = 16
MAX_RECENT_ENTRIES = 20
MAX_USAGE_MODELS = 128
MAX_TEXT_CHARS = 120
COOKIE_DIR = os.path.join(
    os.environ.get("XDG_STATE_HOME", os.path.join(os.path.expanduser("~"), ".local", "state")),
    "omarchy",
    "9router",
)
COOKIE_PATH = os.path.join(COOKIE_DIR, "cookies.txt")
COOKIE_NAME = "cookies.txt"
MAX_COOKIE_BYTES = 64 * 1024


def _secure_state_dirfd():
    base = os.environ.get(
        "XDG_STATE_HOME",
        os.path.join(os.path.expanduser("~"), ".local", "state"),
    )
    full = os.path.normpath(os.path.join(base, "omarchy", "9router"))
    if not os.path.isabs(full):
        raise OSError(errno.EINVAL, "state path is not absolute")
    parts = [p for p in full.split(os.sep) if p not in ("", ".")]
    if ".." in parts:
        raise OSError(errno.EINVAL, "state path escapes")
    euid = os.geteuid()
    cur = os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for i, comp in enumerate(parts):
            managed = i >= len(parts) - 2
            try:
                nxt = os.open(
                    comp, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur
                )
            except FileNotFoundError:
                if not managed:
                    raise
                os.mkdir(comp, 0o700, dir_fd=cur)
                nxt = os.open(
                    comp, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur
                )
            if not stat.S_ISDIR(os.fstat(nxt).st_mode):
                os.close(nxt)
                raise OSError(errno.ENOTDIR, "state component is not a directory")
            st = os.fstat(nxt)
            if managed:
                if st.st_uid != euid or (st.st_mode & 0o022):
                    os.close(nxt)
                    raise OSError(errno.EPERM, "state directory has unsafe owner/mode")
                try:
                    os.fchmod(nxt, 0o700)
                except OSError:
                    pass
            elif st.st_uid not in (0, euid):
                os.close(nxt)
                raise OSError(errno.EPERM, "state parent has unsafe owner")
            os.close(cur)
            cur = nxt
        return cur
    except OSError:
        try:
            os.close(cur)
        except OSError:
            pass
        raise


def _load_cookies_secure(jar):
    try:
        dirfd = _secure_state_dirfd()
    except OSError:
        return
    try:
        try:
            fd = os.open(COOKIE_NAME, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dirfd)
        except OSError:
            return
        try:
            st = os.fstat(fd)
            if (
                not stat.S_ISREG(st.st_mode)
                or st.st_nlink != 1
                or st.st_uid != os.geteuid()
                or (st.st_mode & 0o077)
                or st.st_size > MAX_COOKIE_BYTES
            ):
                return
            total = 0
            chunks = []
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_COOKIE_BYTES:
                    return
                chunks.append(chunk)
            text = b"".join(chunks).decode("utf-8", "replace")
        finally:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            jar._really_load(
                io.StringIO(text), COOKIE_PATH, True, True,
            )
        except (OSError, ValueError, AttributeError):
            pass
        except Exception:
            pass
    finally:
        try:
            os.close(dirfd)
        except OSError:
            pass


def _save_cookies_secure(jar):
    try:
        dirfd = _secure_state_dirfd()
    except OSError:
        return
    try:
        buf = io.StringIO()
        buf.write(http.cookiejar.NETSCAPE_HEADER_TEXT)
        now = time.time()
        for cookie in jar:
            if cookie.discard or (cookie.expires is not None and cookie.is_expired(now)):
                continue
            domain = cookie.domain
            secure = "TRUE" if cookie.secure else "FALSE"
            initial_dot = "TRUE" if domain.startswith(".") else "FALSE"
            expires = "" if cookie.expires is None else str(cookie.expires)
            if cookie.value is None:
                name, value = "", cookie.name
            else:
                name, value = cookie.name, cookie.value
            if cookie.has_nonstandard_attr(http.cookiejar.HTTPONLY_ATTR):
                domain = http.cookiejar.HTTPONLY_PREFIX + domain
            buf.write(
                "\t".join(
                    [domain, initial_dot, cookie.path, secure, expires, name, value]
                )
                + "\n"
            )
        data = buf.getvalue().encode("utf-8")
        if len(data) > MAX_COOKIE_BYTES:
            return
        tmp = ".%s.tmp.%d.%s" % (COOKIE_NAME, os.getpid(), secrets.token_hex(8))
        try:
            tmpfd = os.open(
                tmp,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
                dir_fd=dirfd,
            )
        except OSError:
            return
        try:
            try:
                os.fchmod(tmpfd, 0o600)
            except OSError:
                pass
            st = os.fstat(tmpfd)
            if (
                not stat.S_ISREG(st.st_mode)
                or st.st_nlink != 1
                or st.st_uid != os.geteuid()
            ):
                raise OSError(errno.EPERM, "temp cookie file is unsafe")
            view = memoryview(data)
            while view:
                written = os.write(tmpfd, view)
                view = view[written:]
            os.fsync(tmpfd)
        except OSError:
            try:
                os.close(tmpfd)
            except OSError:
                pass
            try:
                os.unlink(tmp, dir_fd=dirfd)
            except OSError:
                pass
            return
        try:
            os.close(tmpfd)
        except OSError:
            try:
                os.unlink(tmp, dir_fd=dirfd)
            except OSError:
                pass
            return
        try:
            os.rename(tmp, COOKIE_NAME, src_dir_fd=dirfd, dst_dir_fd=dirfd)
            try:
                os.fsync(dirfd)
            except OSError:
                pass
        except OSError:
            try:
                os.unlink(tmp, dir_fd=dirfd)
            except OSError:
                pass
    finally:
        try:
            os.close(dirfd)
        except OSError:
            pass


def fail(reason):
    sys.stdout.write(json.dumps({"ok": False, "error": reason}) + "\n")
    sys.stdout.flush()


class SameOriginRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Redirect policy: same origin only.

    The cookie jar authenticates the configured dashboard origin; following
    a redirect to any other host would leak that auth context and hand a
    server control over where responses come from. Cross-origin hops are
    refused; same-origin hops follow as normal.
    """

    def __init__(self, origin):
        super().__init__()
        self.origin = origin  # (scheme, netloc)

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parts = urllib.parse.urlparse(newurl)
        if (parts.scheme, parts.netloc) != self.origin:
            raise urllib.error.HTTPError(
                newurl, code, "cross-origin redirect blocked by policy", headers, fp
            )
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def read_bounded(resp, limit=MAX_RESPONSE_BYTES):
    """Read a response body with a hard byte ceiling.

    Pre-checks Content-Length when declared, then streams in chunks and
    refuses anything past `limit` (reads limit+1 to detect overflow).
    """
    try:
        declared = int(resp.headers.get("Content-Length") or 0)
    except (ValueError, TypeError):
        declared = 0
    if declared > limit:
        raise RuntimeError("dashboard response too large (%d bytes)" % declared)
    total = 0
    chunks = []
    while True:
        chunk = resp.read(65536)
        if not chunk:
            break
        total += len(chunk)
        if total > limit:
            raise RuntimeError("dashboard response exceeds %d byte limit" % limit)
        chunks.append(chunk)
    return b"".join(chunks)


def build_opener(base):
    jar = http.cookiejar.MozillaCookieJar()
    jar.filename = COOKIE_PATH
    _load_cookies_secure(jar)
    origin = urllib.parse.urlparse(base)
    redirects = SameOriginRedirectHandler((origin.scheme, origin.netloc))
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar), redirects
    )
    opener.addheaders = [("User-Agent", "omarchy-9router-monitor/1.0")]
    return opener, jar


def get(opener, base, path):
    url = base.rstrip("/") + path
    try:
        with opener.open(url, timeout=TIMEOUT) as resp:
            return resp.status, read_bounded(resp)
    except urllib.error.HTTPError as exc:
        try:
            body = read_bounded(exc)
        except (OSError, RuntimeError):
            body = b""
        return exc.code, body
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RuntimeError("cannot reach dashboard: %s" % exc)


def do_login(opener, jar, base, password):
    payload = json.dumps({"password": password}).encode("utf-8")
    request = urllib.request.Request(
        base.rstrip("/") + "/api/auth/login",
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    try:
        with opener.open(request, timeout=TIMEOUT) as resp:
            status = resp.status
            try:
                body = json.loads(read_bounded(resp).decode("utf-8", "replace") or "{}")
            except ValueError:
                body = {}
    except urllib.error.HTTPError as exc:
        try:
            raw = read_bounded(exc).decode("utf-8", "replace")
        except (OSError, RuntimeError):
            raw = ""
        try:
            body = json.loads(raw or "{}")
        except ValueError:
            body = {}
        status = exc.code
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RuntimeError("cannot reach dashboard: %s" % exc)
    if status == 429:
        raise RuntimeError(
            "dashboard locked after too many attempts (%s)"
            % (body.get("error") or "try again later")
        )
    if status == 403 and body.get("mustChangePassword"):
        raise RuntimeError(
            "dashboard password must be changed on the local machine first"
        )
    if status != 200 or not body.get("success"):
        raise RuntimeError(body.get("error") or "login rejected")
    try:
        _save_cookies_secure(jar)
    except OSError:
        pass
    return True


def parse_sse_first_data(raw):
    if isinstance(raw, (bytes, bytearray)):
        text = bytes(raw).decode("utf-8", "replace")
    else:
        text = str(raw)
    for chunk in text.split("\n\n"):
        for line in chunk.splitlines():
            line = line.strip()
            if line.startswith("data:"):
                payload = line[len("data:"):].strip()
                try:
                    return json.loads(payload)
                except ValueError:
                    continue
    return None


def clip(value, limit=MAX_TEXT_CHARS):
    return str(value or "").strip()[:limit]


def norm_active(items):
    out = []
    if not isinstance(items, list):
        return out
    for entry in items:
        if len(out) >= MAX_ACTIVE_ENTRIES:
            break
        if not isinstance(entry, dict):
            continue
        model = clip(entry.get("model"))
        if not model:
            continue
        try:
            count = int(entry.get("count") or 1)
        except (ValueError, TypeError):
            count = 1
        out.append(
            {
                "model": model,
                "provider": clip(entry.get("provider")),
                "account": clip(entry.get("account")),
                "count": max(1, min(99, count)),
            }
        )
    return out


def norm_recent(items):
    out = []
    if not isinstance(items, list):
        return out
    for entry in items:
        if len(out) >= MAX_RECENT_ENTRIES:
            break
        if not isinstance(entry, dict):
            continue
        model = clip(entry.get("model"))
        if not model:
            continue
        out.append(
            {
                "model": model,
                "provider": clip(entry.get("provider")),
                "timestamp": clip(entry.get("timestamp"), 64),
                "status": clip(entry.get("status"), 32) or "ok",
            }
        )
    return out


def sse_read1(resp):
    """One raw read of whatever the SSE socket has, bounded, or None on end.

    read1() returns as soon as any bytes land, so event latency tracks the
    server's push instead of waiting to fill a buffer. A socket timeout (the
    stall guard) and clean EOF both read as None.
    """
    try:
        read = getattr(resp, "read1", None) or resp.read
        return read(65536)
    except (TimeoutError, OSError):
        return None


def sse_next_payload(buf):
    """Split the next complete SSE data-payload dict out of `buf`.

    Returns (stats_or_None, remaining_buf). SSE data lines can be tens of KB
    (a full stats snapshot), so the byte buffer splits on newlines
    explicitly — readline(size) would silently split an oversized line and
    corrupt the JSON. Comment lines (": ping") and unparseable payloads are
    skipped.
    """
    while b"\n" in buf:
        raw, buf = buf.split(b"\n", 1)
        line = raw.decode("utf-8", "replace").strip()
        if not line.startswith("data:"):
            continue
        try:
            stats = json.loads(line[len("data:"):].strip())
        except ValueError:
            continue
        if isinstance(stats, dict):
            return stats, buf
    return None, buf


def get_stream_first(opener, base, path):
    """Read just the first SSE data event, then hang up.

    /api/usage/stream never ends (25s keepalives), so this reads until one
    complete data payload lands and drops the connection. Returns
    (status, dict|None).
    """
    url = base.rstrip("/") + path
    try:
        resp = opener.open(url, timeout=STREAM_TIMEOUT)
    except urllib.error.HTTPError as exc:
        return exc.code, None
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RuntimeError("cannot reach dashboard: %s" % exc)
    try:
        if resp.status == 401:
            return 401, None
        buf = b""
        while True:
            stats, buf = sse_next_payload(buf)
            if stats is not None:
                return resp.status, stats
            chunk = sse_read1(resp)
            if not chunk:
                return resp.status, None
            buf += chunk
            if len(buf) > MAX_RESPONSE_BYTES:
                return resp.status, None
    finally:
        try:
            resp.close()
        except OSError:
            pass


def fetch_snapshot(opener, base):
    """Returns (snapshot_dict) or ("unauthorized",) or raises RuntimeError."""
    status, stats = get_stream_first(opener, base, "/api/usage/stream")
    if status == 401:
        return "unauthorized"
    if status == 200 and isinstance(stats, dict):
        return {
            "active": norm_active(stats.get("activeRequests")),
            "recent": norm_recent(stats.get("recentRequests")),
        }
    status, raw = get(opener, base, "/api/usage/stats?period=7d")
    if status == 401:
        return "unauthorized"
    if status == 200 and raw:
        try:
            stats = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            stats = None
        if isinstance(stats, dict):
            return {
                "active": norm_active(stats.get("activeRequests")),
                "recent": norm_recent(stats.get("recentRequests")),
            }
    status, raw = get(opener, base, "/api/usage/request-logs")
    if status == 401:
        return "unauthorized"
    if status == 200 and raw:
        try:
            logs = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            logs = None
        if isinstance(logs, dict) and isinstance(logs.get("logs"), list):
            logs = logs["logs"]
        if isinstance(logs, list) and logs and all(
            isinstance(e, dict) for e in logs
        ):
            return {"active": [], "recent": norm_recent(logs)}
    # Last resort: plain history, newest entry counts as the recent model.
    status, raw = get(opener, base, "/api/usage/history")
    if status == 401:
        return "unauthorized"
    if status == 200 and raw:
        try:
            stats = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            stats = None
        if isinstance(stats, dict):
            return {
                "active": norm_active(stats.get("activeRequests")),
                "recent": norm_recent(stats.get("recentRequests")),
            }
    raise RuntimeError("dashboard returned no usable usage data")


def usage_number(value):
    """Coerce a dashboard counter to a finite non-negative number."""
    try:
        number = float(value)
    except (TypeError, ValueError):
        return 0
    if number != number or number in (float("inf"), float("-inf")) or number < 0:
        return 0
    return number


def norm_usage_models(by_model):
    """Per-model 30-day rows from the stats endpoint's byModel map.

    Mirrors the dashboard's Usage by Model table (rawModel, provider,
    requests, input/output/cached tokens, average speed, last used), sorted
    by total tokens descending. Zero-token (failed-only) rows are dropped so
    the listed rows sum to the grand total. The dashboard leaves lastUsed
    empty for period=30d; it is forwarded when present so the popup can show
    it if the server ever fills it in.
    """
    rows = []
    if not isinstance(by_model, dict):
        return rows
    for key, entry in by_model.items():
        if not isinstance(entry, dict):
            continue
        input_tokens = int(usage_number(entry.get("promptTokens")))
        output_tokens = int(usage_number(entry.get("completionTokens")))
        total = input_tokens + output_tokens
        if total <= 0:
            continue
        model = clip(entry.get("rawModel") or key)
        provider = clip(entry.get("provider"))
        if not provider and key.endswith(")"):
            start = key.rfind("(")
            if start >= 0:
                provider = clip(key[start + 1:-1])
        speed = usage_number(entry.get("avgTps"))
        if speed <= 0:
            speed = usage_number(entry.get("avgSpeed"))
        rows.append({
            "model": model,
            "provider": provider,
            "requests": int(usage_number(entry.get("requests"))),
            "inputTokens": input_tokens,
            "outputTokens": output_tokens,
            "cachedTokens": int(usage_number(entry.get("cachedTokens"))),
            "totalTokens": total,
            "avgSpeed": round(speed, 1),
            "lastUsed": clip(entry.get("lastUsed"), 64),
        })
    rows.sort(key=lambda row: (-row["totalTokens"], -row["requests"], row["model"]))
    return rows[:MAX_USAGE_MODELS]


def fetch_usage(opener, base):
    """30-day token totals plus per-model breakdown from the dashboard.

    Returns ("unauthorized", None), (None, usage_dict), or raises
    RuntimeError. Only aggregate counters and the per-model rows the popup
    renders are forwarded; per-provider and per-account breakdowns stay on
    the dashboard.
    """
    status, raw = get(opener, base, USAGE_PATH)
    if status == 401:
        return "unauthorized", None
    if status != 200 or not raw:
        raise RuntimeError("usage stats unavailable (HTTP %d)" % status)
    try:
        stats = json.loads(raw.decode("utf-8", "replace"))
    except ValueError:
        raise RuntimeError("unreadable usage stats from dashboard")
    if not isinstance(stats, dict):
        raise RuntimeError("unexpected usage stats from dashboard")
    input_tokens = int(usage_number(stats.get("totalPromptTokens")))
    output_tokens = int(usage_number(stats.get("totalCompletionTokens")))
    cached_tokens = int(usage_number(stats.get("totalCachedTokens")))
    requests = int(usage_number(stats.get("totalRequests")))
    errors = int(usage_number(stats.get("totalErrors")))
    success_rate = usage_number(stats.get("successRate"))
    cost = usage_number(stats.get("totalCost"))
    return None, {
        "period": USAGE_PERIOD,
        "requests": requests,
        "errors": errors,
        "successRate": round(success_rate, 1),
        "inputTokens": input_tokens,
        "outputTokens": output_tokens,
        "cachedTokens": cached_tokens,
        "totalTokens": input_tokens + output_tokens,
        "cost": round(cost, 4),
        "models": norm_usage_models(stats.get("byModel")),
    }


def emit_snapshot(stats):
    sys.stdout.write(
        json.dumps(
            {
                "ok": True,
                "authenticated": True,
                "active": norm_active(stats.get("activeRequests")),
                "recent": norm_recent(stats.get("recentRequests")),
            }
        )
        + "\n"
    )
    sys.stdout.flush()


def run_stream(opener, base, max_seconds):
    """Follow /api/usage/stream live, one JSON snapshot per SSE data event.

    The server pushes immediately on every request start/finish (plus a
    ": ping" comment every 25s), so activity shows up in the bar instantly
    instead of at poll boundaries. STREAM_TIMEOUT sits wider than the
    keepalive, so only a genuinely dead connection reads as a stall. Exits 2
    on HTTP 401 (session expired), 1 on stalls/network errors, 0 on clean
    end or --max-seconds expiry.
    """
    url = base.rstrip("/") + "/api/usage/stream"
    try:
        resp = opener.open(url, timeout=STREAM_TIMEOUT)
    except urllib.error.HTTPError as exc:
        return 2 if exc.code == 401 else 1
    except (urllib.error.URLError, TimeoutError, OSError):
        return 1
    if resp.status == 401:
        try:
            resp.close()
        except OSError:
            pass
        return 2
    deadline = time.monotonic() + max_seconds if max_seconds > 0 else None
    buf = b""
    try:
        while True:
            if deadline is not None and time.monotonic() >= deadline:
                return 0
            # Drain every complete payload already buffered before reading
            # more — a burst of events emits back to back.
            stats, buf = sse_next_payload(buf)
            if stats is not None:
                emit_snapshot(stats)
                continue
            chunk = sse_read1(resp)
            if not chunk:
                return 0
            buf += chunk
            if len(buf) > MAX_RESPONSE_BYTES:
                return 1
    finally:
        try:
            resp.close()
        except OSError:
            pass


def main(argv):
    base = "http://localhost:20128"
    login_with_stdin = False
    stream_mode = False
    usage_mode = False
    max_seconds = 0
    for arg in argv[1:]:
        if arg.startswith("--base="):
            base = arg[len("--base="):]
        elif arg == "--password-stdin":
            login_with_stdin = True
        elif arg == "--stream":
            stream_mode = True
        elif arg == "--usage":
            usage_mode = True
        elif arg.startswith("--max-seconds="):
            try:
                max_seconds = max(0, int(arg[len("--max-seconds="):]))
            except ValueError:
                max_seconds = 0
    parsed = urllib.parse.urlparse(base)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        if stream_mode:
            return 1
        fail("invalid dashboard URL")
        return 0

    opener, jar = build_opener(base)
    if login_with_stdin:
        # One line only: the caller keeps the pipe open after writing, so a
        # read-until-EOF here would hang forever.
        try:
            password = sys.stdin.readline().strip()
        except OSError:
            password = ""
        if not password:
            fail("empty password")
            return 0
        try:
            do_login(opener, jar, base, password)
        except RuntimeError as exc:
            if stream_mode:
                return 2 if "Invalid password" in str(exc) or "rejected" in str(exc) else 1
            fail("login failed: %s" % exc)
            return 0

    if stream_mode:
        return run_stream(opener, base, max_seconds)

    if usage_mode:
        try:
            status, usage = fetch_usage(opener, base)
        except RuntimeError as exc:
            fail(str(exc))
            return 0
        if status == "unauthorized":
            sys.stdout.write(json.dumps({"ok": True, "authenticated": False}) + "\n")
        else:
            sys.stdout.write(
                json.dumps({"ok": True, "authenticated": True, "usage": usage}) + "\n"
            )
        sys.stdout.flush()
        return 0

    try:
        snapshot = fetch_snapshot(opener, base)
    except RuntimeError as exc:
        fail(str(exc))
        return 0
    if snapshot == "unauthorized":
        sys.stdout.write(json.dumps({"ok": True, "authenticated": False}) + "\n")
        sys.stdout.flush()
        return 0
    sys.stdout.write(
        json.dumps(
            {
                "ok": True,
                "authenticated": True,
                "active": snapshot.get("active", []),
                "recent": snapshot.get("recent", []),
            }
        )
        + "\n"
    )
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
