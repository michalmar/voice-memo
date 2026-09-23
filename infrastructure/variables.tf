variable "subscription_id" {
  type        = string
  description = "Azure subscription ID."
}

variable "location" {
  type        = string
  default     = "westeurope"
  description = "Azure region."
}

variable "resource_group_name" {
  type        = string
  default     = "rg-voiceprompt-prod"
  description = "App-specific resource group."
}

variable "container_image" {
  type        = string
  description = "Immutable backend image reference."
}

variable "worker_container_image" {
  type        = string
  default     = null
  description = "Optional immutable worker-only image override; null uses container_image."
}

variable "transcript_ttl_hours" {
  type        = number
  default     = 48
  description = "Transcript and raw recovery checkpoint retention in hours; also sizes the orphan-blob lifecycle safety net."

  validation {
    condition     = var.transcript_ttl_hours >= 1 && floor(var.transcript_ttl_hours) == var.transcript_ttl_hours
    error_message = "transcript_ttl_hours must be a positive whole number."
  }
}

variable "entra_tenant_id" {
  type        = string
  description = "Microsoft Entra tenant ID."
}

variable "entra_audience" {
  type        = string
  description = "API application client ID expected in Entra v2 access tokens."
}

variable "entra_required_scope" {
  type        = string
  default     = "VoicePrompt.Access"
  description = "Delegated API scope required in access tokens."
}

variable "allowed_entra_object_ids" {
  type        = list(string)
  sensitive   = true
  default     = []
  description = "Allowed stable Entra user object IDs."
}

variable "foundry_endpoint" {
  type        = string
  default     = ""
  description = "Existing Microsoft Foundry endpoint."
}

variable "foundry_resource_id" {
  type        = string
  default     = ""
  description = "Resource ID of the existing Microsoft Foundry account used for RBAC."
}

variable "speech_endpoint" {
  type        = string
  default     = ""
  description = "Custom Speech endpoint of the existing Foundry account, https://<resource>.cognitiveservices.azure.com."
}

variable "speech_model" {
  type        = string
  default     = "MAI-Transcribe-2"
  description = "Speech enhancedMode model identifier, not an OpenAI deployment name."
}

variable "speech_api_version" {
  type        = string
  default     = "2025-10-15"
  description = "Speech fast transcription REST API version."
}

variable "cleanup_deployment" {
  type        = string
  default     = "gpt-5.6-luna"
  description = "Existing cleanup deployment name."
}

variable "summary_deployment" {
  type        = string
  default     = "gpt-6-sol"
  description = "Existing Foundry deployment used to summarize meeting transcripts."
}

variable "cleanup_temperature" {
  type        = number
  default     = null
  description = "Optional sampling override (0-2). Leave null for reasoning models that reject temperature overrides."

  validation {
    condition     = var.cleanup_temperature == null ? true : var.cleanup_temperature >= 0 && var.cleanup_temperature <= 2
    error_message = "cleanup_temperature must be null or between 0 and 2."
  }
}
