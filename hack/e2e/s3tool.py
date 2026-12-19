#!/usr/bin/env python3
"""Tiny S3 helper for hack/e2e/backups-copy.sh (boto3, path-style, request checksums only when required).

Environment: S3_ENDPOINT, S3_AK, S3_SK (the identity to act as; never printed).
  s3tool.py mb BUCKET                         create the bucket (no error if it exists)
  s3tool.py lsetag BUCKET PREFIX              one "key<TAB>size<TAB>etag" line per object under PREFIX
  s3tool.py ls BUCKET PREFIX                  one "key<TAB>size" line per object under PREFIX, sorted
  s3tool.py copy-backup SRC DST SERVER ID [--no-info]
                                              copy <SERVER>/base/<ID>/ from SRC to DST, backup.info LAST (a completed backup only);
                                              --no-info leaves backup.info out (a control: data without its catalog entry)
  s3tool.py copy-wals SRC DST SERVER          copy <SERVER>/wals/ from SRC to DST
  s3tool.py put BUCKET KEY                    try to write one small object; exit 0 = written, 3 = denied (prints the error code)
  s3tool.py get BUCKET KEY                    try to read an object; exit 0 = read, 3 = denied/missing (prints the error code)
  s3tool.py list-denied BUCKET                try to list a bucket; exit 0 = listed, 3 = denied (prints the error code)
Keys are copied unchanged: the destination bucket carries the same <path>/<SERVER>/... layout, so the same destinationPath
path part works. PREFIX arguments are the full key prefix inside the bucket, e.g. keycloak/keycloak-db/wals/.
"""
import os, sys
import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

c = boto3.client(
    "s3",
    endpoint_url=os.environ["S3_ENDPOINT"],
    aws_access_key_id=os.environ["S3_AK"],
    aws_secret_access_key=os.environ["S3_SK"],
    region_name="us-east-1",
    config=Config(s3={"addressing_style": "path"}, request_checksum_calculation="when_required", response_checksum_validation="when_required"),
)


def keys(bucket, prefix):
    out = []
    for page in c.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        out += [(o["Key"], o["Size"]) for o in page.get("Contents", [])]
    return sorted(out)


def cp(src, dst, key):
    c.copy_object(Bucket=dst, Key=key, CopySource={"Bucket": src, "Key": key})


def main(a):
    cmd = a[0]
    if cmd == "mb":
        try:
            c.create_bucket(Bucket=a[1])
        except ClientError as e:
            if e.response["Error"]["Code"] not in ("BucketAlreadyOwnedByYou", "BucketAlreadyExists"):
                raise
    elif cmd == "lsetag":
        for page in c.get_paginator("list_objects_v2").paginate(Bucket=a[1], Prefix=a[2]):
            for o in page.get("Contents", []):
                print(f"{o['Key']}\t{o['Size']}\t{o['ETag'].strip(chr(34))}")
    elif cmd == "ls":
        for k, s in keys(a[1], a[2]):
            print(f"{k}\t{s}")
    elif cmd == "copy-backup":
        src, dst, server, bid = a[1:5]
        no_info = "--no-info" in a[5:]
        base = f"{server}/base/{bid}/"
        found = [k for k, _ in _all(src, base)]
        info = [k for k in found if k.endswith("/backup.info")]
        if len(info) != 1:
            sys.exit(f"backup {bid}: expected exactly one backup.info under {base}, found {len(info)}")
        for k in found:
            if k != info[0]:
                cp(src, dst, k)
        if not no_info:
            cp(src, dst, info[0])  # the catalog entry last: a copy interrupted before this line is not a backup
        print(f"copied {len(found) - (1 if no_info else 0)} objects of backup {bid}" + (" WITHOUT backup.info" if no_info else ", backup.info last"))
    elif cmd == "copy-wals":
        src, dst, server = a[1:4]
        found = [k for k, _ in _all(src, f"{server}/wals/")]
        for k in found:
            cp(src, dst, k)
        print(f"copied {len(found)} WAL objects")
    elif cmd in ("put", "get", "list-denied"):
        try:
            if cmd == "put":
                c.put_object(Bucket=a[1], Key=a[2], Body=b"x")
            elif cmd == "get":
                c.get_object(Bucket=a[1], Key=a[2])["Body"].read()
            else:
                c.list_objects_v2(Bucket=a[1], MaxKeys=1)
        except ClientError as e:
            print(e.response["Error"]["Code"])
            return 3
        print("ok")
    else:
        sys.exit(__doc__)
    return 0


def _all(bucket, prefix):
    return keys(bucket, prefix)


sys.exit(main(sys.argv[1:]))
