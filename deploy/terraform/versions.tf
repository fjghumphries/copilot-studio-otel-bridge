terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
  }
}

provider "azurerm" {
  features {}

  # Set ARM_SUBSCRIPTION_ID instead if you prefer; azurerm 4.x requires one of the two.
  subscription_id = var.subscription_id

  # Enterprise subscriptions usually register providers centrally, and automatic
  # registration needs subscription-level rights. See variables.tf.
  resource_provider_registrations = var.register_resource_providers ? "extended" : "none"
}
