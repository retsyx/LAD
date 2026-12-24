"""The triangles and polygons of attached STL and OBJ files.

The files come from strangers. The readers accept what CAD, sculpting and
scanning programs write, and refuse a damaged file with the line or byte of the
damage instead of reading past it.
"""
from array import array
import io
import math
import re
import struct
import sys

# As many as the largest admitted binary STL holds.
MAX_FACES = 10_240_000
MAX_VERTICES = 1_000_000
# Numbers written with fewer digits than these may be meant exactly.
MIN_ROUNDED_DECIMALS, MIN_ROUNDED_DIGITS = 3, 6
# Turning and scaling a mesh in single precision moves its corners off a plane
# by less than this many steps between neighboring numbers.
SINGLE_PRECISION_STEPS = 2

_FACET = re.compile(rb"\s*+facet(?:\s++\S++){0,4}?\s++outer\s++loop"
                    + rb"\s++vertex\s++(\S++)\s++(\S++)\s++(\S++)" * 3 + rb"\s++endloop\s++endfacet(?!\S)", re.I)
# Text outside the triangles, such as a solid's name. A triangle may follow in the same line.
_OTHER = re.compile(rb"\s*+(?!(?:facet|outer|vertex|endloop|endfacet)(?!\S))(\S++)"
                    rb"(?:(?!\sfacet\s+normal\s)[^\n])*+", re.I)
_BLANK = re.compile(rb"\s*+\Z")
_STL_TEXT = re.compile(rb"(?<!\S)(?:facet\s+normal|outer\s+loop|vertex)\s", re.I)
_NUMBER = re.compile(rb"[+-]?(\d*)(?:\.(\d*))?(?:[eE]([+-]?\d{1,9}))?")


class MeshFileError(ValueError):
    """What is wrong with a mesh file, and where."""


def read_stl(data, limit=sys.float_info.max, maximum=MAX_FACES):
    """The corners of a binary or ASCII STL's triangles, as an array of shape (triangles, 3, 3)."""
    count = struct.unpack_from("<I", data, 80)[0] if len(data) >= 84 else 0
    end = 84 + 50 * count
    # The bytes of text would make a count far beyond any admitted file.
    if count and end <= len(data):
        return _binary_triangles(data, count, limit, maximum)
    text = _text(data)
    if _STL_TEXT.search(text):
        return _ascii_triangles(text, limit, maximum)
    if not count and len(data) > 84:
        raise MeshFileError(f"The STL's count at byte 80 is 0 triangles, but {len(data) - 84:,} bytes follow it.")
    if count and 0 in data[80:84]:
        raise MeshFileError(f"The STL is incomplete: its {count:,} triangles need {end:,} bytes, but it ends at byte {len(data):,}.")
    if len(data) != 84 and not re.match(rb"\s*+solid(?!\S)", text, re.I):
        raise MeshFileError("The file is neither a binary nor an ASCII STL.")
    raise MeshFileError("The STL holds no triangles. Import a nonempty closed mesh.")


def _binary_triangles(data, count, limit, maximum):
    import numpy as np
    if count > maximum:
        raise MeshFileError(f"The STL has {count:,} triangles, more than the limit of {maximum:,}.")
    record = np.dtype([("normal", "<f4", 3), ("corners", "<f4", (3, 3)), ("attribute", "<u2")])

    @np.errstate(invalid="ignore")
    def read(count, start):
        return np.frombuffer(data, record, count, start)["corners"].astype(float)
    corners = read(count, 84)
    wrong = _out_of_range(corners, limit)
    if wrong is not None:
        raise MeshFileError(f"Triangle {wrong + 1:,} of the STL, at byte {84 + 50 * wrong:,}, has invalid or out-of-range coordinates.")
    # Some programs append data of their own. Bytes that read as one more
    # triangle mean instead that the count is wrong.
    end = 84 + 50 * count
    if len(data) - end >= 50:
        extra = read(1, end)
        if _out_of_range(extra, min(limit, 1e9)) is None and len(np.unique(extra[0], axis=0)) == 3:
            raise MeshFileError(f"The STL's count at byte 80 is {count:,} triangles, but more follow at byte {end:,}.")
    return corners


def _ascii_triangles(text, limit, maximum):
    import numpy as np
    values, position, ended = array("d"), 0, False
    while True:
        if facet := _FACET.match(text, position):
            try:
                values.extend(map(float, facet.groups()))
            except ValueError:
                raise _broken_facet(text, position) from None
            if len(values) > 9 * maximum:
                raise MeshFileError(f"The STL has more than the limit of {maximum:,} triangles.")
            position, ended = facet.end(), False
        elif other := _OTHER.match(text, position):
            word = other[1].lower()
            position, ended = other.end(), word.startswith(b"end") or ended and word != b"solid"
        elif _BLANK.match(text, position):
            break
        else:
            raise _broken_facet(text, position)
    corners = np.array(values).reshape(-1, 3, 3)
    wrong = _out_of_range(corners, limit)
    if wrong is not None:
        vertices = re.finditer(rb"(?<!\S)vertex(?!\S)", text, re.I)
        start = next(match.start() for index, match in enumerate(vertices) if index == 3 * wrong)
        raise MeshFileError(f"Triangle {wrong + 1:,} of the STL, at line {_line(text, start):,}, has invalid or out-of-range coordinates.")
    # A closed surface is complete without the last line too.
    if not ended and not _closed(corners):
        raise MeshFileError(f"The STL is incomplete: it ends at line {_last_line(text):,} without “endsolid”.")
    return corners


def _broken_facet(text, position):
    """What keeps the text at this position from being a triangle."""
    words = re.compile(rb"\S++").finditer(text, position)
    for want in ("facet", "loop", *("vertex", None, None, None) * 3, "endloop", "endfacet"):
        word = next(words, None)
        if want == "loop":
            # The normal stands before “outer loop”. It is not used.
            for _ in range(5):
                if word and word[0].lower() != b"loop":
                    word = next(words, None)
        if word is None:
            return MeshFileError(f"The STL is incomplete: it ends inside a triangle at line {_last_line(text):,}.")
        if want is None:
            try:
                float(word[0])
            except ValueError:
                return _not_a_number(_line(text, word.start()), [word[0]], float)
        elif word[0].lower() != want.encode():
            return MeshFileError(f"Line {_line(text, word.start()):,} of the STL makes an incomplete triangle: "
                                 f"{_quoted(word[0])} stands where “{want}” belongs.")
    return MeshFileError(f"The STL has an unreadable triangle at line {_line(text, position):,}.")


class ObjMesh:
    """An OBJ file's polygons, each a list of its corners, and the line of each."""

    def __init__(self, text):
        self.polygons, self.lines = [], array("Q")
        self._text, self._written = text, None

    def rounding(self, polygon):
        """How far rounding can move each coordinate of this polygon, at most.

        That is one step of the last decimal or significant digit that the file
        writes, and what single precision, in which most programs keep a mesh,
        adds to it.
        """
        if self._written is None:
            decimals = digits = 0
            for line in re.finditer(rb"^[ \t]*v[ \t]([^\n#]*)", self._text, re.M):
                numbers = line[1].split()
                if len(numbers) == 4 and float(numbers[3]) != 1:
                    # The weight changes the coordinates after they were rounded.
                    decimals = digits = math.inf
                for number in filter(None, map(_NUMBER.fullmatch, numbers[:3])):
                    fraction = number[2] or b""
                    decimals = max(decimals, len(fraction) - int(number[3] or 0))
                    digits = max(digits, len((number[1] + fraction).lstrip(b"0")))
            self._written, self._text = (decimals, digits), None
        decimals, digits = self._written
        largest = max(abs(value) for corner in polygon for value in corner)
        if not largest:
            return 0.0
        written = 0.0
        if decimals >= MIN_ROUNDED_DECIMALS:
            written = 10.0 ** -decimals
        if digits >= MIN_ROUNDED_DIGITS:
            written = max(written, 10.0 ** (math.floor(math.log10(largest)) + 1 - digits))
        return written + SINGLE_PRECISION_STEPS * 2.0 ** (math.frexp(largest)[1] - 24)


def read_obj(data, limit=sys.float_info.max):
    """Read the vertices and faces of an OBJ. Every other statement is left out."""
    mesh = ObjMesh(_text(data))
    vertices, unusable = [], {}
    # One line at a time: a list of them all could take many times the file's size.
    lines = enumerate(io.BytesIO(mesh._text), 1)
    for number, line in lines:
        fields = line.split(b"#", 1)[0].split(None, MAX_VERTICES + 1)
        if not fields or fields[0] not in (b"v", b"f"):
            continue
        place = number
        # Only these statements go on after a backslash: a comment or a name
        # can end in one of its own.
        while fields[-1].endswith(b"\\") and len(fields) <= MAX_VERTICES + 1:
            _, line = next(lines, (None, None))
            if line is None:
                raise MeshFileError(f"The OBJ is incomplete: it ends inside the statement at line {place:,}.")
            fields[-1] = fields[-1][:-1]
            if not fields[-1]:
                fields.pop()
            fields += line.split(b"#", 1)[0].split(None, MAX_VERTICES + 1)
        if len(fields) > MAX_VERTICES + 1:
            raise MeshFileError(f"Line {place:,} of the OBJ has more than {MAX_VERTICES:,} values.")
        if fields[0] == b"v":
            try:
                values = [float(field) for field in fields[1:]]
            except ValueError:
                raise _not_a_number(place, fields[1:], float) from None
            if len(values) not in (3, 4, 6, 7):
                raise MeshFileError(f"The vertex at line {place:,} of the OBJ does not have three coordinates, "
                                    "which a weight or a color can follow.")
            point = values[:3]
            if len(values) == 4:
                if not values[3]:
                    raise MeshFileError(f"The vertex at line {place:,} of the OBJ has a weight of zero.")
                point = [value / values[3] for value in point]
            # Scanners write vertices without a position, which no face uses.
            if not (abs(point[0]) <= limit and abs(point[1]) <= limit and abs(point[2]) <= limit):
                unusable[len(vertices)] = place
            vertices.append(point)
            if len(vertices) > MAX_VERTICES:
                raise MeshFileError(f"The OBJ has more than the limit of {MAX_VERTICES:,} vertices.")
            continue
        try:
            indices = [int(field.split(b"/", 1)[0]) for field in fields[1:]]
        except ValueError:
            raise _not_a_number(place, [field.split(b"/", 1)[0] for field in fields[1:]], int) from None
        if len(indices) < 3:
            raise MeshFileError(f"The face at line {place:,} of the OBJ has fewer than three corners.")
        count = len(vertices)
        indices = [index - 1 if index > 0 else count + index if index < 0 else -1 for index in indices]
        if min(indices) < 0 or max(indices) >= count:
            raise MeshFileError(f"The face at line {place:,} of the OBJ uses a vertex that is not among the {count:,} before it.")
        if unusable and not unusable.keys().isdisjoint(indices):
            wrong = next(unusable[index] for index in indices if index in unusable)
            raise MeshFileError(f"The vertex at line {wrong:,} of the OBJ has invalid or out-of-range coordinates.")
        if len(mesh.lines) == MAX_FACES:
            raise MeshFileError(f"The OBJ has more than the limit of {MAX_FACES:,} faces.")
        mesh.polygons.append([vertices[index] for index in indices])
        mesh.lines.append(place)
    if not mesh.polygons:
        raise MeshFileError("The OBJ holds no faces. Import a nonempty closed mesh.")
    return mesh


def _text(data):
    """A file's bytes with ASCII words and numbers, whatever the encoding of its names, and lines that end in a line feed."""
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        data = data.decode("utf-16", "replace").encode("utf-8", "replace")
    data = data.removeprefix(b"\xef\xbb\xbf")
    return data.replace(b"\r\n", b"\n").replace(b"\r", b"\n") if b"\r" in data else data


def _line(text, position):
    return text.count(b"\n", 0, position) + 1


def _last_line(text):
    return _line(text, len(text.rstrip()))


def _quoted(word):
    return "“" + "".join(letter if letter.isprintable() else "\ufffd" for letter in word[:40].decode("utf-8", "replace")) + "”"


def _not_a_number(line, words, kind):
    for word in words:
        try:
            kind(word)
        except ValueError:
            return MeshFileError(f"{_quoted(word)} at line {line:,} is not a {'number' if kind is float else 'vertex number'}.")
    return MeshFileError(f"Line {line:,} holds an unreadable number.")


def _out_of_range(corners, limit):
    """The first triangle with a coordinate beyond the limit, or none at all."""
    import numpy as np
    wrong = ~(np.abs(corners) <= limit).all(axis=(1, 2))
    return int(wrong.argmax()) if wrong.any() else None


def _closed(corners):
    """Whether an even number of triangles meets at every edge."""
    import numpy as np
    points = np.unique(corners.reshape(-1, 3), axis=0, return_inverse=True)[1].reshape(-1, 3)
    edges = np.sort(np.stack([points, np.roll(points, -1, axis=1)], axis=-1).reshape(-1, 2), axis=1)
    return not (np.unique(edges, axis=0, return_counts=True)[1] % 2).any()
