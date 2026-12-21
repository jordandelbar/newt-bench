# /// script
# requires-python = ">=3.12"
# dependencies = ["boto3==1.44.23"]
# ///
"""Reads and writes the bucket with the keys from tools/creds.sh.

  s3.py url get|put KEY HOURS   print a pre-signed link
  s3.py exists KEY              exit 0 if the object exists
  s3.py upload FILE KEY         upload (multipart for large files)
  s3.py cat KEY                 print an object
  s3.py sync PREFIX DIR         download the objects under PREFIX that DIR lacks
"""

import os
import pathlib
import sys

import boto3
import botocore.config
import botocore.exceptions

REGION = os.environ.get("SCW_DEFAULT_REGION", "fr-par")
BUCKET = os.environ["BUCKET"]
s3 = boto3.client(
    "s3",
    region_name=REGION,
    endpoint_url=f"https://s3.{REGION}.scw.cloud",
    aws_access_key_id=os.environ["SCW_ACCESS_KEY"],
    aws_secret_access_key=os.environ["SCW_SECRET_KEY"],
    config=botocore.config.Config(signature_version="s3v4"),
)

command, *args = sys.argv[1:]
if command == "url":
    method, key, hours = args
    operation = {"get": "get_object", "put": "put_object"}[method]
    print(s3.generate_presigned_url(operation, Params={"Bucket": BUCKET, "Key": key}, ExpiresIn=int(hours) * 3600))
elif command == "exists":
    try:
        s3.head_object(Bucket=BUCKET, Key=args[0])
    except botocore.exceptions.ClientError as e:
        # Only a missing object: an access error must not read as "not uploaded yet".
        if e.response["Error"]["Code"] not in ("404", "NoSuchKey"):
            raise
        sys.exit(1)
elif command == "upload":
    s3.upload_file(args[0], BUCKET, args[1])
elif command == "cat":
    sys.stdout.buffer.write(s3.get_object(Bucket=BUCKET, Key=args[0])["Body"].read())
elif command == "sync":
    prefix, target = args[0], pathlib.Path(args[1])
    target.mkdir(parents=True, exist_ok=True)
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix=prefix):
        for item in page.get("Contents", []):
            dest = target / item["Key"].removeprefix(prefix)
            if not dest.exists():
                s3.download_file(BUCKET, item["Key"], str(dest))
                print(f"downloaded {dest}")
else:
    sys.exit(__doc__)
