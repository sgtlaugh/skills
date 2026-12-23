"""What marks a gough note in a pending review: scan, gen and verify must agree on it."""
import re

NOTE = re.compile(r'gough-note|delete this comment before', re.I)
