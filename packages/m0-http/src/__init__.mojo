"""
`m0-http`: HTTP framework components for the M0 framework.

Depends on: m0-core (hashing for ETags)

Provides the router, `Views` and `Fragment`, sessions, the login and grant
verification, content negotiation, ETags, SSE and the `Feed`, and worker
supervision with the shared page.
"""

from .router import Mount, Query, Router, MatchResult, reverse, url_for
from .views import (
    Views, ViewService, RESOURCE_EDIT, RESOURCE_ITEM, RESOURCE_NEW,
)
from .fragment import PageShell, page_or_fragment, vary_on_fragment_headers, wants_fragment
from .html import (
    Datastar, ElementKind, Fragment, Html, Htmx, RequestHeader, Vocabulary, attr, el, flag, text, void,
)
from .form import Form, form, is_form, parse_form
from .draft import Control, Draft, Fields
from .login import (
    Login, SignIn, csrf_header, csrf_input, csrf_refusal, no_store,
    refuse_signed_out, CSRF_FIELD, CSRF_HEADER, LOGIN_TTL_DEFAULT, LOGIN_TTL_MAX,
)
from .grant import (
    GrantKey, GrantKeys, KeyRing, GrantVerdict, verify_grant, grant_key_id, session_binding,
    base64url, GRANT_KEY_ENV, GRANT_PREV_KEY_ENV,
)
from .session import (
    SessionKeys, SessionVerdict, csrf_token, issue_session, session_cookie_line,
    session_refused, verify_session,
)
from .content_negotiation import AcceptResult, parse_accept
from .etag import compute_etag, etag_matches
from .cached import Cached, conditional
from .feed import Feed, since_of, FEED_SLOT_BUDGET
from .live import LIVE_INIT
from .reply import (
    accept_header,
    body_string,
    empty,
    html,
    json,
    no_content,
    param_int,
    problem,
    redirect,
    vary,
    vary_accept,
)
from .reload import MtimeScanner, ScanResult
from .static import (
    StaticFiles, content_type_for, static_headers, svg_policy_for,
    SVG_SANDBOX_POLICY,
)
from .sse import (
    format_sse_event,
    format_sse_heartbeat,
    split_sse_lines,
    sse_data_payload,
    NO_EVENT_ID,
    SSERegistry,
    ReplayJournal,
    sse_response,
    SSE_CONTENT_TYPE,
    accepts_zstd,
    zstd_acceptable,
)
from .multiworker import (
    EX_CONFIG, SharedAtomics, WorkerSupervisor, exit_worker, shared_fetch_add,
    shared_load, shared_store,
)
from .cmdline import is_long_flag, parse_int, read_long_flag
from .doctor import DOCTOR_OK, Report
from .parallel_runtime import PARALLEL_RUNTIME_IMAGE, parallel_runtime_linked
from .prefork import (
    bind_accept_share, prefork_accept_share, prefork_bus, prefork_page,
    shared_id_addr,
)
from .threads import (
    ThreadSet, ThreadBlock, ShutdownFanout, dup_fd, read_one_byte_blocking,
    BLK_INDEX, BLK_LISTEN_FD, BLK_SHUTDOWN_FD, BLK_BUS_FD, BLK_USER, BLK_STATUS,
    BLK_LANE, BLK_TURN_ADDR, BLK_QOS,
    request_qos_class, QOS_CLASS_USER_INTERACTIVE, QOS_CLASS_USER_INITIATED,
    STATUS_OK, STATUS_RAISED, STATUS_NEVER_RAN,
)
from .ws import WSHub
from .cors import CorsConfig, apply_cors_headers
from .log import LogEntry, log_json, log_access
from .signal import (
    create_shutdown_pipe, ShutdownHandle,
    install_shutdown_signals, shutdown_signals_active,
)
from .health import HealthRegistry
from .config import AppConfig, listen_host, parse_env_int, threads_conflict
from .mojo_pool import JOIN_TIMEOUT_NS, MojoPool, PoolContext, PoolHandler
