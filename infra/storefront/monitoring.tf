# Storefront alerts, owned by the Storefront team. All are log search alerts on log-moonshot-storefront,
# checked every minute over the last five minutes, raised on the resource in _ResourceId and resolved
# automatically. No action group: the SRE Agent reads Azure Monitor alerts itself.

# Log search alerts keep the resource group's region (East US 2); it cannot change once a rule exists.
data "azurerm_resource_group" "storefront" {
  name = local.resource_group
}

locals {
  alert_tags = merge(local.tags, { component = "monitoring" })
}

# The line has stopped moving: the storefront asks the Data Platform to admit guests from a queue, the
# Data Platform refuses with an error code, and nobody from that queue was admitted in the window.
# Failures without a code (network errors, an app restarting) are not refusals, so a deployment or
# restart does not fire it. One row per stalled queue, raised on the storefront's Application Insights.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "waiting_room_stalled" {
  name                    = "Waiting room stalled"
  display_name            = "Waiting room stalled"
  description             = "Guests are waiting in a storefront waiting-room queue, the Data Platform is refusing to admit them, and nobody from that queue has been admitted in the window."
  resource_group_name     = local.resource_group
  location                = data.azurerm_resource_group.storefront.location
  scopes                  = [azurerm_log_analytics_workspace.main.id]
  severity                = 2
  evaluation_frequency    = "PT1M"
  window_duration         = "PT5M"
  auto_mitigation_enabled = true
  enabled                 = true
  tags                    = local.alert_tags

  criteria {
    query                   = <<-KQL
      AppMetrics
      | where Name in ('waitingroom.admission_failures', 'waitingroom.admitted')
      | extend Queue = tostring(Properties.queue),
          Refused = Name == 'waitingroom.admission_failures' and tostring(Properties.upstreamCode) !in ('', 'undefined')
      | summarize Refusals = sumif(Sum, Refused), Admitted = sumif(Sum, Name == 'waitingroom.admitted') by Queue, _ResourceId
      | where Refusals > 0 and Admitted == 0
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThanOrEqual"
    threshold               = 1
    resource_id_column      = "_ResourceId"

    failing_periods {
      number_of_evaluation_periods             = 1
      minimum_failing_periods_to_trigger_alert = 1
    }
  }
}

# The admission worker is running with a different rate than Terraform set: some instance logs an
# admitCount or everySeconds for a queue that differs from local.waiting_room_policy. This catches a
# portal edit promoted by a slot swap within minutes, before the line builds up (2026-12-24: admitCount
# 5 -> 1 at 14:03Z, noticed only when 60+ guests were waiting at 14:08Z). Queues that Terraform does not
# list, and ticks from builds that do not log the rate, are ignored. Resolves once the rates match again.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "waiting_room_policy_drift" {
  name                    = "Waiting-room policy drift"
  display_name            = "Waiting-room policy drift"
  description             = "The storefront admission worker is admitting at a different rate (admitCount/everySeconds) than WAITING_ROOM_POLICY in Terraform. Compare the production and staging app settings with infra/storefront/main.tf."
  resource_group_name     = local.resource_group
  location                = data.azurerm_resource_group.storefront.location
  scopes                  = [azurerm_log_analytics_workspace.main.id]
  severity                = 2
  evaluation_frequency    = "PT1M"
  window_duration         = "PT5M"
  auto_mitigation_enabled = true
  enabled                 = true
  tags                    = local.alert_tags

  criteria {
    query                   = <<-KQL
      let Expected = datatable(Queue: string, ExpectedAdmitCount: int, ExpectedEverySeconds: int) [
        ${join(", ", [for entry in local.waiting_room_policy : "'${entry.queue}', ${entry.admitCount}, ${entry.everySeconds}"])}
      ];
      AppTraces
      | where Message == 'Waiting-room admission'
      | extend Queue = tostring(Properties.queue), AdmitCount = toint(Properties.admitCount), EverySeconds = toint(Properties.everySeconds)
      | where isnotnull(AdmitCount)
      | join kind=inner Expected on Queue
      | where AdmitCount != ExpectedAdmitCount or EverySeconds != ExpectedEverySeconds
      | summarize Ticks = count() by Queue, AdmitCount, ExpectedAdmitCount, EverySeconds, ExpectedEverySeconds, _ResourceId
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThanOrEqual"
    threshold               = 1
    resource_id_column      = "_ResourceId"

    failing_periods {
      number_of_evaluation_periods             = 1
      minimum_failing_periods_to_trigger_alert = 1
    }
  }
}

# Checkout is failing: the storefront answers POST /api/reservations with server errors. Read from
# App Service's own HTTP logs, which are exact and independent of the application's telemetry.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "checkout_failures" {
  name                    = "Storefront checkout failures"
  display_name            = "Storefront checkout failures"
  description             = "Checkout requests to the storefront (POST /api/reservations) are being answered with server errors."
  resource_group_name     = local.resource_group
  location                = data.azurerm_resource_group.storefront.location
  scopes                  = [azurerm_log_analytics_workspace.main.id]
  severity                = 2
  evaluation_frequency    = "PT1M"
  window_duration         = "PT5M"
  auto_mitigation_enabled = true
  enabled                 = true
  tags                    = local.alert_tags

  criteria {
    query                   = "AppServiceHTTPLogs | where CsMethod == 'POST' and CsUriStem =~ '/api/reservations' and ScStatus >= 500 | project TimeGenerated, _ResourceId, ScStatus"
    time_aggregation_method = "Count"
    operator                = "GreaterThanOrEqual"
    threshold               = 10
    resource_id_column      = "_ResourceId"

    failing_periods {
      number_of_evaluation_periods             = 1
      minimum_failing_periods_to_trigger_alert = 1
    }
  }
}

# On-call drill: fires once when someone opens /drill/on-call on the storefront, and resolves itself
# when that request leaves the window. Used to rehearse the response plan without breaking anything.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "on_call_drill" {
  name                    = "Storefront on-call drill"
  display_name            = "Storefront on-call drill"
  description             = "Drill only: someone opened /drill/on-call on the storefront to test the on-call response. Nothing is broken."
  resource_group_name     = local.resource_group
  location                = data.azurerm_resource_group.storefront.location
  scopes                  = [azurerm_log_analytics_workspace.main.id]
  severity                = 3
  evaluation_frequency    = "PT1M"
  window_duration         = "PT5M"
  auto_mitigation_enabled = true
  enabled                 = true
  tags                    = local.alert_tags

  criteria {
    query                   = "AppServiceHTTPLogs | where CsUriStem =~ '/drill/on-call' | project TimeGenerated, _ResourceId"
    time_aggregation_method = "Count"
    operator                = "GreaterThanOrEqual"
    threshold               = 1
    resource_id_column      = "_ResourceId"

    failing_periods {
      number_of_evaluation_periods             = 1
      minimum_failing_periods_to_trigger_alert = 1
    }
  }
}

# This rule was first created outside Terraform; adopt it rather than recreate it.
import {
  to = azurerm_monitor_scheduled_query_rules_alert_v2.checkout_failures
  id = "/subscriptions/cb47277e-5e03-40e1-a7b1-3db3d3940eab/resourceGroups/rg-moonshot-storefront/providers/Microsoft.Insights/scheduledQueryRules/Storefront checkout failures"
}
