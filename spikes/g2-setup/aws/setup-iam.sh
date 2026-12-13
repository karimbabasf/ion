#!/usr/bin/env bash
# One-time setup, run with a short-lived admin session (aws login --profile ion-admin).
# Creates IAM user ion-g2-cli with the least-privilege policy in iam-policy.json,
# stores its access key in the Keychain (never on disk), wires profile `ion` to read
# it through credential_process, and creates a 50 USD monthly cost budget.
#
#   BUDGET_EMAIL=you@example.com ./setup-iam.sh
set -euo pipefail

ADMIN=ion-admin
USER_NAME=ion-g2-cli
POLICY_NAME=IonG2WatcherEC2
KEYCHAIN_SERVICE=ion-aws-g2-cli
HERE=$(cd "$(dirname "$0")" && pwd)
: "${BUDGET_EMAIL:?set BUDGET_EMAIL to the address that gets budget alerts}"

admin() { aws --profile "$ADMIN" "$@"; }
ACCOUNT=$(admin sts get-caller-identity --query Account --output text)
POLICY_ARN="arn:aws:iam::$ACCOUNT:policy/$POLICY_NAME"

admin iam get-user --user-name "$USER_NAME" >/dev/null 2>&1 \
  || admin iam create-user --user-name "$USER_NAME" --tags Key=Project,Value=ion-g2 >/dev/null

if admin iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
  # Keep at most 5 versions: drop the oldest non-default one before adding.
  OLD=$(admin iam list-policy-versions --policy-arn "$POLICY_ARN" \
    --query 'Versions[?!IsDefaultVersion]|sort_by(@,&CreateDate)[0].VersionId' --output text)
  [ "$OLD" != "None" ] && admin iam delete-policy-version --policy-arn "$POLICY_ARN" --version-id "$OLD"
  admin iam create-policy-version --policy-arn "$POLICY_ARN" \
    --policy-document "file://$HERE/iam-policy.json" --set-as-default >/dev/null
else
  admin iam create-policy --policy-name "$POLICY_NAME" \
    --policy-document "file://$HERE/iam-policy.json" >/dev/null
fi
admin iam attach-user-policy --user-name "$USER_NAME" --policy-arn "$POLICY_ARN"

# Access key: only create one if the Keychain has none, and never print the secret.
if ! security find-generic-password -s "$KEYCHAIN_SERVICE" -a ion >/dev/null 2>&1; then
  admin iam create-access-key --user-name "$USER_NAME" --output json \
    | jq -c '{Version: 1, AccessKeyId: .AccessKey.AccessKeyId, SecretAccessKey: .AccessKey.SecretAccessKey}' \
    | { read -r CREDS; security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a ion \
          -l "Ion AWS CLI key for $USER_NAME" -w "$CREDS"; }
  echo "access key stored in Keychain $KEYCHAIN_SERVICE"
fi

aws configure set credential_process \
  "/usr/bin/security find-generic-password -s $KEYCHAIN_SERVICE -a ion -w" --profile ion
aws configure set region ap-northeast-1 --profile ion
aws configure set output json --profile ion

if ! admin budgets describe-budget --account-id "$ACCOUNT" --budget-name ion-monthly-50 >/dev/null 2>&1; then
  SUB="[{\"SubscriptionType\":\"EMAIL\",\"Address\":\"$BUDGET_EMAIL\"}]"
  admin budgets create-budget --account-id "$ACCOUNT" \
    --budget '{"BudgetName":"ion-monthly-50","BudgetLimit":{"Amount":"50","Unit":"USD"},"TimeUnit":"MONTHLY","BudgetType":"COST"}' \
    --notifications-with-subscribers "[
      {\"Notification\":{\"NotificationType\":\"ACTUAL\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":80,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":$SUB},
      {\"Notification\":{\"NotificationType\":\"ACTUAL\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":100,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":$SUB},
      {\"Notification\":{\"NotificationType\":\"FORECASTED\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":100,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":$SUB}]"
  echo "budget ion-monthly-50 created"
fi

echo "profile ion: $(aws --profile ion sts get-caller-identity --query Arn --output text)"
