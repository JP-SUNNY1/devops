# Turns the Compose stack's Application dashboard into the Kubernetes one.
#
#   jq -f k8s/monitoring/dashboard.jq observability/grafana/dashboards/application.json
#
# The two stacks show the same application, so the dashboard is derived, not
# copied: a change to the original reaches both. Three things differ on
# Kubernetes:
#   1. the Prometheus `job` label is the Service name, devops-task, not `app`
#   2. there is no Loki in the cluster, so the log panels are removed
#   3. Tempo is there, so a table of recent traces takes their place

.uid = "devops-app-k8s"
| .title = "Application (Kubernetes)"
# The only variable was the log search box.
| .templating.list = []
| .panels |= map(select((.datasource.uid? // "") != "loki"))
| .panels |= map(
    if .type == "row" and (.title | startswith("Logs"))
    then .title = "Alerts and recent traces"
    else .
    end
  )
| .panels += [
    {
      id: 30,
      type: "table",
      title: "Recent traces (click a trace id to open it)",
      datasource: { type: "tempo", uid: "tempo" },
      gridPos: { x: 0, y: 22, w: 12, h: 8 },
      targets: [
        {
          refId: "A",
          datasource: { type: "tempo", uid: "tempo" },
          queryType: "traceql",
          query: "{resource.service.name=\"devops-task\"}",
          limit: 20,
          tableType: "traces"
        }
      ]
    }
  ]
| (.. | strings) |= gsub("job=\\\"app\\\""; "job=\"devops-task\"")
