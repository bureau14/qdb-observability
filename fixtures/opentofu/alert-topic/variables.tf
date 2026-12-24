variable "region" {
  type        = string
  description = "AWS region to deploy into."
}

variable "name" {
  type        = string
  description = "Name tag of the topic and of the queue, and the start of their names. A random suffix follows it."

  # A queue name holds at most 80 characters, and the suffix takes 27.
  validation {
    condition     = can(regex("^[a-zA-Z0-9_-]{1,50}$", var.name))
    error_message = "The name must have 1 to 50 letters, digits, hyphens and underscores."
  }
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "Tags for every resource, in addition to Name."
}
