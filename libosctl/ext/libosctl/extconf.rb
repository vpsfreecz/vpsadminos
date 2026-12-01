require 'mkmf'

extension_name = 'libosctl/native'
dir_config(extension_name)
have_func('rb_fork_pid_namespace')
have_func('rb_fork_in_pid_namespace')
create_makefile(extension_name)
