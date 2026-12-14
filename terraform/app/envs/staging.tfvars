# Staging: small and cheap, verbose logs, short retention.
environment           = "staging"
instance_type         = "t3.micro"
log_level             = "debug"
log_retention_days    = 7
initial_image_tag     = "1.0.0"
allowed_ingress_cidrs = ["0.0.0.0/0"]
