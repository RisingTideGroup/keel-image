#!/usr/bin/env bash
# Plays the controllers and the kubelet: one pod with the digest the tag had when the Deployment last changed.
last=
while :; do
 g=$(kubectl -n keel-test get deploy private-app -o jsonpath='{.metadata.uid}/{.metadata.generation} {.spec.template.spec.containers[0].image}' 2>/dev/null) || { last=; sleep 1; continue; }
 if [ "$g" != "$last" ]; then last=$g; img=${g#* }; d=$(cat reg/"${img##*:}"); n=p$RANDOM
  kubectl -n keel-test delete pod --all --force --grace-period=0 >/dev/null 2>&1
  printf 'apiVersion: v1\nkind: Pod\nmetadata: {name: %s, namespace: keel-test, labels: {app: private-app}}\nspec: {containers: [{name: app, image: "%s"}]}\n' $n "$img" | kubectl create -f -
  kubectl -n keel-test patch pod $n --subresource=status -p "{\"status\":{\"containerStatuses\":[{\"name\":\"app\",\"image\":\"$img\",\"imageID\":\"${img%:*}@$d\",\"ready\":false,\"restartCount\":1,\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\"}}}]}}"
 fi; sleep 1; done
