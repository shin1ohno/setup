# frozen_string_literal: true
#
# s3-backup: daily backup of sensitive files to S3, encrypted with GPG
# (cookbooks/s3-backup). An operator creates its config file and the GPG key on the
# holder.
include_cookbook "s3-backup"
