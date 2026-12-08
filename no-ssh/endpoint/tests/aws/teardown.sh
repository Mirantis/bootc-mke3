#!/usr/bin/env bash
# Terminate every instance and delete every security group that has the tag Purpose=PRODENG-3891-poc.
set -uo pipefail
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-2}"
ids=$(aws ec2 describe-instances --filters Name=tag:Purpose,Values=PRODENG-3891-poc Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)
if [ -n "$ids" ]; then
  # shellcheck disable=SC2086
  aws ec2 terminate-instances --instance-ids $ids --query 'TerminatingInstances[].CurrentState.Name' --output text
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --instance-ids $ids
fi
groups=$(aws ec2 describe-security-groups --filters Name=tag:Purpose,Values=PRODENG-3891-poc --query 'SecurityGroups[].GroupId' --output text)
# Groups can refer to each other. Remove the rules first, then delete the groups.
for g in $groups; do
  perms=$(aws ec2 describe-security-groups --group-ids "$g" --query 'SecurityGroups[0].IpPermissions' --output json)
  [ "$perms" = "[]" ] || aws ec2 revoke-security-group-ingress --group-id "$g" --ip-permissions "$perms" >/dev/null 2>&1
done
for g in $groups; do
  aws ec2 delete-security-group --group-id "$g" >/dev/null 2>&1 && echo "deleted $g" || echo "could not delete $g"
done
echo "left over instances: $(aws ec2 describe-instances --filters Name=tag:Purpose,Values=PRODENG-3891-poc Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text)"
echo "left over groups: $(aws ec2 describe-security-groups --filters Name=tag:Purpose,Values=PRODENG-3891-poc --query 'SecurityGroups[].GroupId' --output text)"
