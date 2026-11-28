import json
import os
import socket
import struct
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from urllib.error import HTTPError, URLError
from urllib.request import urlopen


def traffic_ready(host, region):
    try:
        with urlopen(f"https://{host}/traffic-ready", timeout=3) as response:
            payload = json.load(response)
            return response.status == 200 and payload == {"ready": True, "region": region}
    except (OSError, HTTPError, URLError, ValueError):
        return False


def postgres_reachable(host):
    try:
        with socket.create_connection((host, 5432), timeout=2) as conn:
            conn.sendall(struct.pack("!II", 8, 80877103))  # PostgreSQL TLS negotiation
            return conn.recv(1) == b"S"
    except OSError:
        return False


def recovery_signals(east_app, east_db, west_app, west_db, east_is_writer, west_is_eligible):
    west_ready = west_app and west_db and west_is_eligible
    full_east_loss = east_is_writer and not east_app and not east_db and west_ready
    return {
        "EastTrafficReady": east_app,
        "EastDatabaseReachable": east_db,
        "WestTrafficReady": west_app,
        "WestDatabaseReachable": west_db,
        "WestEligibleForPromotion": west_ready,
        "EastOutageWithWestReady": full_east_loss,
    }


def handler(event, _context):
    import boto3
    from botocore.config import Config

    # Ignore stale schedule retries instead of publishing a fresh outage signal from old events.
    if event.get("time"):
        event_time = datetime.fromisoformat(event["time"].replace("Z", "+00:00"))
        if (datetime.now(timezone.utc) - event_time).total_seconds() > 90:
            return {"ignored": "stale scheduled event"}

    config = Config(connect_timeout=2, read_timeout=3, retries={"total_max_attempts": 2})
    rds = boto3.client("rds", config=config)
    with ThreadPoolExecutor(max_workers=4) as pool:
        east_app = pool.submit(traffic_ready, os.environ["EAST_HOST"], "us-east-1")
        east_db = pool.submit(postgres_reachable, os.environ["EAST_DB"])
        west_app = pool.submit(traffic_ready, os.environ["WEST_HOST"], "us-west-2")
        west_db = pool.submit(postgres_reachable, os.environ["WEST_DB"])

        # The SDK uses the West endpoint for all control-plane reads.
        [cluster] = rds.describe_global_clusters(
            GlobalClusterIdentifier=os.environ["GLOBAL_CLUSTER"]
        )["GlobalClusters"]
        members = {member["DBClusterArn"]: member for member in cluster["GlobalClusterMembers"]}
        [west_cluster] = rds.describe_db_clusters(
            DBClusterIdentifier=os.environ["WEST_CLUSTER_ID"]
        )["DBClusters"]
        east_is_writer = members.get(os.environ["EAST_ARN"], {}).get("IsWriter") is True
        west_is_eligible = (
            members.get(os.environ["WEST_ARN"], {}).get("IsWriter") is False
            and west_cluster["Status"] == "available"
            and bool(west_cluster["DBClusterMembers"])
        )
        signals = recovery_signals(
            east_app.result(), east_db.result(), west_app.result(), west_db.result(),
            east_is_writer, west_is_eligible
        )

    boto3.client("cloudwatch", config=config).put_metric_data(
        Namespace="Northline/DisasterRecovery",
        MetricData=[
            {"MetricName": name, "Value": int(value), "Unit": "Count",
             "Dimensions": [{"Name": "Lab", "Value": os.environ["LAB_PREFIX"]}]}
            for name, value in signals.items()
        ]
    )
    print(json.dumps(signals))
    return signals
