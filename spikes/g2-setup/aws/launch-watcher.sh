#!/usr/bin/env bash
# Launch one Nitro Enclaves parent instance in Tokyo for the G2 watcher.
# Without --yes it only prints the plan and the hourly price; nothing is created.
#
#   ./launch-watcher.sh                    # plan only
#   ./launch-watcher.sh --yes              # launch c7g.large
#   TYPE=c7g.xlarge ./launch-watcher.sh --yes
#
# Bills by the hour from launch until teardown-watcher.sh terminates it.
set -euo pipefail

export AWS_PROFILE=ion AWS_REGION=ap-northeast-1
TYPE=${TYPE:-c7g.large}
NAME=ion-g2-watcher
KEY_FILE=$HOME/.ssh/ion-g2-watcher
TAGS="{Key=Project,Value=ion-g2},{Key=Name,Value=$NAME}"

INFO=$(aws ec2 describe-instance-types --instance-types "$TYPE" --output json)
ARCH=$(jq -r '.InstanceTypes[0].ProcessorInfo.SupportedArchitectures[0]' <<<"$INFO")
VCPU=$(jq -r '.InstanceTypes[0].VCpuInfo.DefaultVCpus' <<<"$INFO")
MEM=$(jq -r '.InstanceTypes[0].MemoryInfo.SizeInMiB' <<<"$INFO")
ENCLAVE=$(jq -r '.InstanceTypes[0].NitroEnclavesSupport' <<<"$INFO")
[ "$ENCLAVE" = "supported" ] || { echo "$TYPE does not support Nitro Enclaves" >&2; exit 1; }

# Enclave share: Graviton with 2 vCPUs may give only 1; x86 must give whole cores (2).
if [ "$ARCH" = "arm64" ] && [ "$VCPU" -le 2 ]; then ENC_CPU=1; else ENC_CPU=2; fi
ENC_MEM=$(( MEM / 2 > 4096 ? 4096 : MEM / 2 ))

PRICE=$(aws pricing get-products --region us-east-1 --service-code AmazonEC2 --output json \
  --filters Type=TERM_MATCH,Field=instanceType,Value="$TYPE" \
            Type=TERM_MATCH,Field=regionCode,Value=ap-northeast-1 \
            Type=TERM_MATCH,Field=operatingSystem,Value=Linux \
            Type=TERM_MATCH,Field=tenancy,Value=Shared \
            Type=TERM_MATCH,Field=preInstalledSw,Value=NA \
            Type=TERM_MATCH,Field=capacitystatus,Value=Used \
  | jq -r '.PriceList[0] | fromjson | .terms.OnDemand[].priceDimensions[].pricePerUnit.USD')
VOL_GB=16

echo "Plan: 1 x $TYPE ($ARCH, $VCPU vCPU, $MEM MiB) in ap-northeast-1, enclave $ENC_CPU vCPU / $ENC_MEM MiB"
printf 'Cost: %s USD/hour on demand, about %.0f USD/month running 24/7, plus %s GB gp3 (~%.2f USD/month)\n' \
  "$PRICE" "$(echo "$PRICE * 730" | bc -l)" "$VOL_GB" "$(echo "$VOL_GB * 0.096" | bc -l)"
if [ "${1:-}" != "--yes" ]; then echo "Plan only. Re-run with --yes to launch."; exit 0; fi

RUNNING=$(aws ec2 describe-instances --filters Name=tag:Project,Values=ion-g2 \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)
[ -z "$RUNNING" ] || { echo "Already have ion-g2 instance(s): $RUNNING. Tear down first." >&2; exit 1; }

[ -f "$KEY_FILE" ] || ssh-keygen -q -t ed25519 -N '' -C "$NAME" -f "$KEY_FILE"
aws ec2 describe-key-pairs --key-names "$NAME" >/dev/null 2>&1 || aws ec2 import-key-pair \
  --key-name "$NAME" --public-key-material "fileb://$KEY_FILE.pub" \
  --tag-specifications "ResourceType=key-pair,Tags=[$TAGS]" >/dev/null

VPC=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$NAME" Name=vpc-id,Values="$VPC" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group --group-name "$NAME" --description "Ion G2 watcher, SSH from one IP" \
    --vpc-id "$VPC" --tag-specifications "ResourceType=security-group,Tags=[$TAGS]" \
    --query GroupId --output text)
fi
MY_IP=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 \
  --cidr "$MY_IP/32" >/dev/null 2>&1 || true

AMI_ARCH=$([ "$ARCH" = "arm64" ] && echo arm64 || echo x86_64)
AMI=$(aws ssm get-parameter --name "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-$AMI_ARCH" \
  --query Parameter.Value --output text)

USER_DATA=$(cat <<EOF
#!/bin/bash
set -eux
dnf install -y aws-nitro-enclaves-cli aws-nitro-enclaves-cli-devel
usermod -aG ne ec2-user
usermod -aG docker ec2-user
sed -i "s/^memory_mib:.*/memory_mib: $ENC_MEM/; s/^cpu_count:.*/cpu_count: $ENC_CPU/" /etc/nitro_enclaves/allocator.yaml
systemctl enable --now nitro-enclaves-allocator.service
systemctl enable --now docker
EOF
)

ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TYPE" --key-name "$NAME" \
  --security-group-ids "$SG" --enclave-options Enabled=true \
  --metadata-options HttpTokens=required,HttpEndpoint=enabled \
  --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$VOL_GB,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}" \
  --tag-specifications "ResourceType=instance,Tags=[$TAGS]" "ResourceType=volume,Tags=[$TAGS]" \
  --user-data "$USER_DATA" --query 'Instances[0].InstanceId' --output text)
echo "Launched $ID, waiting for it to run..."
aws ec2 wait instance-running --instance-ids "$ID"
IP=$(aws ec2 describe-instances --instance-ids "$ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
echo "Running: $ID at $IP"
echo "SSH:     ssh -i $KEY_FILE ec2-user@$IP   (Nitro CLI is ready about 2 minutes after boot)"
echo "Stop billing: $(dirname "$0")/teardown-watcher.sh"
