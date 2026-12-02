package CVSLogwatcher::Action::SFTP;

# talking to remote device over SFTP

use v5.36;
use Moo;
with 'CVSLogwatcher::Roles::Logger';

use Feature::Compat::Try;
use Net::SFTP::Foreign;

# backreference to parent target
has target => ( is => 'ro', required => 1 );

# token replacements value store
has repl => ( is => 'ro', required => 1 );

# temporary directory for receiving file(s)
has tempdir => ( is => 'ro', required => 1 );

# these come from configuration
has user     => ( is => 'ro', required => 1 );
has password => ( is => 'ro', required => 1 );
has cd       => ( is => 'ro', required => 1 );
has files    => ( is => 'ro', default => sub {[]} );

#-------------------------------------------------------------------------------
# convert expect configuration into instance constructor arguments; this expects
# sftp_config with reference to target configuration hash
around BUILDARGS => sub ($orig, $class, %args)
{
  if($args{sftp_config} && ref $args{sftp_config}) {
    my $c = $args{sftp_config};

    # simple attributes
    foreach my $key (qw(user password cd files)) {
      if($c->{$key}) { $args{$key} = $c->{$key} }
    }
  }

  return \%args;
};

#-------------------------------------------------------------------------------
sub run ($self, $host, @rest)
{
  my $logger = $self->logger->prefix($host->tag);

  # open stderr filehandle for ssh and send it to blackhole
  open(my $stderr, '>', '/dev/null') or die 'Unable to open /dev/null';

  # establish SFTP connection
  my $sftp = Net::SFTP::Foreign->new(
    $host->name,
    user => $self->user,
    password => $self->repl->replace($self->password),
    stderr_fh => $stderr,
    more => [
      -o => 'PubKeyAuthentication=no',
      -o => 'PreferredAuthentications=password',
      -o => 'StrictHostKeyChecking=no',
      -o => 'UserKnownHostsFile=/dev/null',
    ],
  );
  $sftp->die_on_error('Unable to connect to ' . $host->name);
  $logger->info('Connected to %s', $host->name);

  # list target directory and select file to download
  my $dir = $sftp->ls($self->cd);
  my $file_to_get;

  $sftp->die_on_error('Unable to list directory on ' . $host->name);

  for my $candidate ($self->files->@*) {
    if(grep { $candidate eq $_->{filename}  } @$dir) {
      $file_to_get = $candidate;
      last;
    }
  }

  # abort if no file to download was found
  if(!$file_to_get) {
    die(sprintf(
      "File %s does not exist on %s\n",
      join(' or ', $self->files->@*), $host->name
    ));
  }

  # log selected file
  $logger->info('Selected file %s for download', $file_to_get);

  # change directory
  $sftp->setcwd($self->cd);
  $sftp->die_on_error('Unable to cd to ' . $self->cd . ' on ' . $host->name);

  # get the file, the local file is stored in the temp directory and for the
  # filename the hostname of remote host is used
  my $local_dir = $self->tempdir;
  my $local_file = $local_dir->child($file_to_get);

  $logger->info('Receiving %s -> %s', $file_to_get, $local_file);

  $sftp->get($file_to_get, $local_file);
  $sftp->die_on_error('Failed to receive file %s ' . $local_file);

  # wrap the file with CVSL::File instance and return
  return CVSLogwatcher::File->new(file => $local_file, target => $self->target);
}

1;
