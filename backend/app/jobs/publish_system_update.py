"""Publish or withdraw an approved inbox announcement using operator ADC."""

import argparse
import json
import os
import re
from pathlib import Path

from firebase_admin import firestore

from app.jobs.firestore_runtime import get_firestore_client

ROUTES = frozenset({"/home", "/resources", "/risk-map"})
AUDIT = "systemUpdatePublications"
MAX_RECIPIENTS = 200


def validate(publication_id, announcement):
    if not isinstance(publication_id, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", publication_id):
        raise ValueError("Use a lowercase publication ID of at most 64 characters")
    if not isinstance(announcement, dict) or set(announcement) != {"title", "body", "route", "uids", "approval"}:
        raise ValueError("Expected title, body, route, uids and approval")
    for key, limit in (("title", 120), ("body", 1000), ("approval", 120)):
        value = announcement[key]
        if not isinstance(value, str) or not 1 <= len(value.strip()) <= limit:
            raise ValueError(f"Invalid {key}")
    route = announcement["route"]
    if not isinstance(route, str) or route not in ROUTES:
        raise ValueError("Unapproved announcement route")
    uids = announcement["uids"]
    if (
        not isinstance(uids, list) or not 1 <= len(uids) <= MAX_RECIPIENTS
        or any(not isinstance(uid, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", uid) for uid in uids)
        or len(set(uids)) != len(uids)
    ):
        raise ValueError("Provide 1 to 200 distinct Firebase UIDs")


def _item(db, uid, publication_id):
    return db.collection("userAlerts").document(uid).collection("items").document(
        f"system-update:{publication_id}"
    )


def publish(db, publication_id, announcement):
    validate(publication_id, announcement)
    batch = db.batch()
    audit = db.collection(AUDIT).document(publication_id)
    batch.create(audit, {**announcement, "publishedAt": firestore.SERVER_TIMESTAMP})
    item = {
        "title": announcement["title"].strip(),
        "body": announcement["body"].strip(),
        "category": "system_update",
        "deepLink": announcement["route"],
        "createdAt": firestore.SERVER_TIMESTAMP,
        "read": False,
    }
    for uid in announcement["uids"]:
        batch.create(_item(db, uid, publication_id), item)
    batch.commit(timeout=20)


def withdraw(db, publication_id):
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", publication_id):
        raise ValueError("Invalid publication ID")
    audit = db.collection(AUDIT).document(publication_id)

    @firestore.transactional
    def remove(transaction):
        publication = audit.get(transaction=transaction, timeout=5).to_dict()
        if publication is None:
            raise ValueError("Publication does not exist")
        if "withdrawnAt" in publication:
            return
        for uid in publication["uids"]:
            transaction.delete(_item(db, uid, publication_id))
        transaction.update(audit, {"withdrawnAt": firestore.SERVER_TIMESTAMP})

    remove(db.transaction())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", required=True)
    parser.add_argument("action", choices=("publish", "withdraw"))
    parser.add_argument("publication_id")
    parser.add_argument("--announcement", type=Path)
    args = parser.parse_args()
    if (args.action == "publish") != (args.announcement is not None):
        parser.error("--announcement is required for publish only")
    os.environ["FIREBASE_PROJECT_ID"] = args.project
    if args.action == "publish":
        announcement = json.loads(args.announcement.read_text(encoding="utf-8"))
        validate(args.publication_id, announcement)
        publish(get_firestore_client(), args.publication_id, announcement)
    else:
        withdraw(get_firestore_client(), args.publication_id)
    print(f"{args.action} completed for {args.publication_id}")


if __name__ == "__main__":
    main()
