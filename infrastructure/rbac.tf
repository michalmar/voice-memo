locals {
  storage_roles = toset([
    "Storage Blob Data Contributor",
    "Storage Queue Data Contributor",
    "Storage Table Data Contributor",
  ])
}

resource "azurerm_role_assignment" "storage" {
  for_each = local.storage_roles

  scope                = azurerm_storage_account.main.id
  role_definition_name = each.value
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
}

resource "azurerm_role_assignment" "web_pubsub" {
  scope                = azurerm_web_pubsub.main.id
  role_definition_name = "Web PubSub Service Owner"
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
}

resource "azurerm_role_assignment" "foundry" {
  count = var.foundry_resource_id == "" ? 0 : 1

  scope                = var.foundry_resource_id
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
}

resource "azurerm_role_assignment" "registry" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
}

resource "azurerm_role_assignment" "speech" {
  count = var.foundry_resource_id == "" ? 0 : 1

  scope                = var.foundry_resource_id
  role_definition_name = "Cognitive Services Speech User"
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
}

# Live dictation needs Microsoft.CognitiveServices/accounts/MAI/realtime/action,
# which the Speech and OpenAI roles lack. Cognitive Services User grants every
# data action on the account and can also list keys, so it is opt-in.
resource "azurerm_role_assignment" "cognitive_services_user" {
  count = var.grant_cognitive_services_user && var.foundry_resource_id != "" ? 1 : 0

  scope                = var.foundry_resource_id
  role_definition_name = "Cognitive Services User"
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
}
