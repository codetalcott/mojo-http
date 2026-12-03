"""`m0 docs [PAGE]`: the Mojo stack's pages, as this m0 ships them.

The pages are the site's (https://m0serve.dev/mojo/), carried in the wheel
unedited, so what is read here describes the framework that is installed
and not the newest release. They are Markdown on stdout: no pager, no
network, no toolchain.

A link between two of the pages becomes the command that prints the other,
since the site's copy is the one thing this exists to avoid. Any other
relative link becomes the file at the commit the wheel was built from.
"""

import posixpath
import re
import sys

from m0 import paths

GITHUB = "https://github.com/codetalcott/mojo-http"

# name -> (the file in the tree, which the wheel carries by its last part;
# what the page answers)
PAGES = {
    "overview": ("docs/MOJO.md", "what m0 is for, the API by piece, the m0 command"),
    "quickstart": ("packaging/m0/QUICKSTART.md", "a project, a build, a served page, tests, an image"),
    "host": ("docs/MOJO_HOST.md", "main, workers and threads, flags, every refusal"),
    "views": ("docs/MOJO_VIEWS.md", "views, forms, replies, fragments, URLs, sessions, streams"),
    "deploy": ("docs/MOJO_DEPLOY.md", "the release build, the image, Fly.io"),
    "ramp": ("docs/MOJO_RAMP.md", "one views module inside m0serve and as its own binary"),
}

_LINK = re.compile(r"\]\(([\w./-]+\.(?:md|txt))(#[\w-]+)?\)")


def localise(text, source, commit):
    """`text`, with its relative links pointing where a reader of the
    installed page can follow them."""
    names = {rel: name for name, (rel, _) in PAGES.items()}

    def link(found):
        rel = posixpath.normpath(posixpath.join(posixpath.dirname(source), found[1]))
        if rel in names:
            return f"](m0 docs {names[rel]})"
        return f"]({GITHUB}/blob/{commit}/{rel}{found[2] or ''})"

    return _LINK.sub(link, text)


def run(args):
    if args.page is None:
        width = max(map(len, PAGES))
        for name, (_, about) in PAGES.items():
            print(f"m0 docs {name:<{width}}  {about}")
        return 0
    source, _ = PAGES[args.page]
    text = (paths.docs_dir() / posixpath.basename(source)).read_text(encoding="utf-8")
    sys.stdout.write(localise(text, source, paths.build_info()["commit"]))
    return 0
