variable "region" {
  type        = string
  description = "AWS region to deploy into."
}

variable "name" {
  type        = string
  description = "Name of the topic and of the queue."
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "Tags for every resource, in addition to Name."
}
