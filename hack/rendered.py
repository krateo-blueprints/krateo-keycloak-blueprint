"""Compares two renders object by object. Used by the gates that compare this chart with a release or with origin/main: how a value
is quoted in the text says nothing about the object, so the parsed documents are compared, not the bytes."""
import yaml


def same(a, b):
    return a == b or [d for d in yaml.safe_load_all(a) if d] == [d for d in yaml.safe_load_all(b) if d]
