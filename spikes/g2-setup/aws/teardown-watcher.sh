#!/usr/bin/env bash
# Remove everything launch-watcher.sh created: every instance tagged Project=ion-g2,
# its security group, key pair and any leftover tagged volume. Then prove nothing
# tagged ion-g2 is left that bills.
#
#   ./teardown-watcher.sh            # do it
#   ./teardown-watcher.sh --dry-run  # only list what exists
set -euo pipefail

export AWS_PROFILE=ion AWS_REGION=ap-northeast-1
NAME=ion-g2-watcher
TAG=Name=tag:Project,Values=ion-g2

IDS=$(aws ec2 describe-instances --filters "$TAG" \
  Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down \
  --query 'Reservations[].Instances[].InstanceId' --output text)
SG=$(aws ec2 describe-security-groups --filters "$TAG" --query 'SecurityGroups[].GroupId' --output text)
KEY=$(aws ec2 describe-key-pairs --filters "$TAG" --query 'KeyPairs[].KeyName' --output text)

echo "Instances: ${IDS:-none}"
echo "Security groups: ${SG:-none}"
echo "Key pairs: ${KEY:-none}"
[ "${1:-}" = "--dry-run" ] && exit 0

if [ -n "$IDS" ]; then
  aws ec2 terminate-instances --instance-ids $IDS >/dev/null
  echo "Terminating $IDS..."
  aws ec2 wait instance-terminated --instance-ids $IDS
fi
for g in $SG; do aws ec2 delete-security-group --group-id "$g"; done
for k in $KEY; do aws ec2 delete-key-pair --key-name "$k" >/dev/null; done
for v in $(aws ec2 describe-volumes --filters "$TAG" Name=status,Values=available \
  --query 'Volumes[].VolumeId' --output text); do aws ec2 delete-volume --volume-id "$v"; done

LEFT=$(aws ec2 describe-instances --filters "$TAG" \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)
VOLS=$(aws ec2 describe-volumes --filters "$TAG" --query 'Volumes[].VolumeId' --output text)
if [ -z "$LEFT$VOLS" ]; then echo "Clean: no ion-g2 instance or volume left."; else
  echo "STILL PRESENT: instances=[$LEFT] volumes=[$VOLS]" >&2; exit 1; fi
