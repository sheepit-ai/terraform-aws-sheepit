#!/bin/sh
# Proves examples/secrets-operator-policy.json does what the README "Who writes the secrets"
# section says, using IAM's own evaluator (`aws iam simulate-custom-policy`). Read-only: it calls
# no write API and creates nothing, but it needs AWS credentials with iam:SimulateCustomPolicy.
#
# The simulator proves the policy document, not live AWS behaviour. The ssm:Policies key and its
# semantics (a String flag, "true" when the request includes a parameter policy) come from AWS's
# documented pattern:
#   https://docs.aws.amazon.com/systems-manager/latest/userguide/parameter-store-policy-conditions.html
#   https://docs.aws.amazon.com/service-authorization/latest/reference/list_awssystemsmanager.html
#
# IAM has no condition key for the parameter tier among the keys relevant to Parameter Store
# writes (see the Systems Manager page of the AWS Service Authorization Reference), so
# "Advanced tier" is not directly deniable. The two Advanced-only features that ARE expressible are denied: parameter
# policies (ssm:Policies) and resource policies (PutResourcePolicy).
#
# Usage: AWS_REGION=us-east-1 ACCOUNT_ID=111122223333 scripts/check-operator-policy.sh
set -eu

case ${ACCOUNT_ID:-} in
	[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
	*) echo "ACCOUNT_ID must be exactly 12 digits" >&2; exit 2 ;;
esac
case ${AWS_REGION:-} in
	'' | *[!a-z0-9-]*) echo "AWS_REGION must match ^[a-z0-9-]+\$" >&2; exit 2 ;;
esac
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
region=${AWS_REGION:?set AWS_REGION}
account=${ACCOUNT_ID:?set ACCOUNT_ID (12 digits)}
policy=$(sed -e "s/REGION/$region/g" -e "s/ACCOUNT_ID/$account/g" "$here/../examples/secrets-operator-policy.json")
param="arn:aws:ssm:$region:$account:parameter/sheepit/jwt-access-secret"
other="arn:aws:ssm:$region:$account:parameter/other/thing"

fail=0
# decision <action> <resource> <expected> [context-entries...]
decision() {
	action=$1 resource=$2 expected=$3
	shift 3
	got=$(aws iam simulate-custom-policy --policy-input-list "$policy" --action-names "$action" \
		--resource-arns "$resource" "$@" --query 'EvaluationResults[0].EvalDecision' --output text)
	if [ "$got" = "$expected" ]; then
		echo "ok    $action on ${resource##*:} ($expected)"
	else
		echo "FAIL  $action on ${resource##*:}: expected $expected, got $got" >&2
		fail=1
	fi
}

decision ssm:PutParameter "$param" allowed
decision ssm:PutParameter "$param" explicitDeny \
	--context-entries ContextKeyName=ssm:Policies,ContextKeyValues=true,ContextKeyType=string
decision ssm:PutParameter "$other" implicitDeny
decision ssm:GetParameter "$param" implicitDeny
decision ssm:GetParameters "$param" implicitDeny
decision ssm:GetParameter "$other" implicitDeny
decision ssm:PutParameter "arn:aws:ssm:eu-nowhere-9:$account:parameter/sheepit/x" implicitDeny
decision ssm:PutParameter "arn:aws:ssm:$region:999999999999:parameter/sheepit/x" implicitDeny
decision ssm:PutResourcePolicy "$param" explicitDeny
decision ssm:DeleteParameter "$param" explicitDeny
decision ssm:DeleteParameters "$param" explicitDeny
exit "$fail"
