package CVSLogwatcher::Action::Expect;

# talking to remote hosts using the Expect module

use v5.36;
use Moo;
with 'CVSLogwatcher::Roles::Logger';

use Feature::Compat::Try;
use Expect;

use CVSLogwatcher::Misc;
use CVSLogwatcher::File;

# backreference to parent target
has target => ( is => 'ro', required => 1 );

# token replacements value store
has repl => ( is => 'ro', required => 1 );

# these come directly from configuration passed in 'expect_config' argument to
# the constructor
has spawn => ( is => 'ro', required => 1 );
has sleep => ( is => 'ro', default => 1 );
has deftask => ( is => 'ro' );
has tasks => ( is => 'ro', default => sub {{}} );
has chats => ( is => 'ro', default => sub {{}} );
has expmax => ( is => 'ro', default => 300 );

#------------------------------------------------------------------------------
# convert expect configuration into instance constructor arguments; this expects
# expect_config with reference to target configuration hash
around BUILDARGS => sub ($orig, $class, %args)
{
  if($args{expect_config} && ref $args{expect_config}) {
    my $c = $args{expect_config};

    # simple attributes
    foreach my $key (qw(spawn sleep deftask expmax)) {
      if($c->{$key}) { $args{$key} = $c->{$key} }
    }

    # attribute 'tasks'
    if($c->{tasks} && ref $c->{tasks}) {
      my %tasks;
      foreach my $key (keys $c->{tasks}->%*) {
        if($c->{tasks}{$key}{seq} && ref $c->{tasks}{$key}{seq}) {
          $tasks{$key} = $c->{tasks}{$key}{seq};
        }
      }
      $args{tasks} = \%tasks;
    }

    # attribute 'chats'
    $args{chats} = $c->{chats} if $c->{chats} && ref $c->{chats};
  }

  return \%args;
};

#------------------------------------------------------------------------------
# Return task by its name; FIXME more configuration checks needed
sub get_task ($self, $task = undef)
{
  # if task not specified, use default task
  $task = $self->deftask unless $task;

  # if task still not defined, throw exception
  die 'No task specified' unless $task;

  # return either task identification or the content of the task itself with
  # taskname prepended as the first list element
  if(wantarray) {
    return ($task, $self->tasks->{$task}->@*);
  } else {
    return $task;
  }
}

#------------------------------------------------------------------------------
# Execute specified task (or default task if not specified). Returns list
# of files that were created during executing this task.
sub run ($self, $host, $task = undef)
{
  my $logger = $self->logger->prefix($host->tag);
  my @files;

  # create local Repl instance
  my $repl = $self->repl->add_value(
    '%H' => $host->host_nodomain,
    '%h' => $host->name
  );

  # get the spawn string
  my $spawn = $repl->replace($self->spawn);

  # get sequence of chats to perform
  my ($task_name, @chats) = $self->get_task($task);
  die 'Wrong or undefined task' unless @chats;

  if(@chats) {
    $logger->info(
      'Running task "%s" with %d chats', $task_name, scalar(@chats)
    );
    $logger->debug('Chats: %s', join(', ', @chats));
  } else {
    $logger->fatal('Task "%s" has no chats, aborting', $task_name);
    return ();
  }

  # establish a connection with the remote host
  $logger->debug('Spawning Expect instance (%s)', $spawn);
  my $exh = Expect->spawn($spawn) or do {
    $logger->fatal('Failed to spawn Expect instance');
    return ();
  };
  $exh->log_stdout(0);
  $exh->restart_timeout_upon_receive(1);
  $exh->match_max(8192);

  try {

    # iterate over all chats in the task
    foreach my $chid (@chats) {
      my $chat = $self->chats->{$chid};

      # iterate over chat lines
      my $line_count = 1;
      foreach my $chline (@$chat) {
        my ($look, $resp, $log, $prompt) = @$chline;
        $logger->debug(
          'Chat %s %d/%d', $chid, $line_count, scalar(@$chat)
        );

        # hide passwords, make CR visible
        my $resp_cloaked = $resp;
        $resp_cloaked = '***' if $look =~ /password/i;
        $resp_cloaked = '[CR]' if $resp eq "\r";

        # open transcript of the session
        if($log && $log ne '-') {
          $log = $repl->replace($log);
          $exh->log_file($log, 'w') or die "Failed to open file '$log'";
          push(@files, $log);
          $logger->info('Logfile opened: %s', $log);
        }

        # wait for expected string to arrive from remote
        $logger->debug(
          'Expect string(%d): %s', $line_count, $repl->replace($look)
        );
        $exh->expect(
          $self->expmax, '-re', $repl->replace($look)
        ) or die;
        my @g = $exh->matchlist;
        $logger->debug(
          'Expect receive(%d): %s', $line_count, $exh->match()
        );
        $logger->debug(
          'Expect groups(%d): %s', $line_count, join(',', @g)
        ) if @g;

        # close log if the log filename is '-'
        if($log && $log eq '-') {
          $logger->info('Closing logfile');
          $exh->log_file(undef);
        }

        # make capture groups available for further matching in the expect
        # strings
        $repl->add_capture_groups(@g);

        # establish prompt token %P for further matching
        $repl->add_value('%P' => quotemeta($repl->replace($prompt))) if $prompt;

        # additional delay
        sleep($self->sleep) if $self->sleep;

        # send response
        $logger->debug(
          'Expect send(%d): %s', $line_count, $repl->replace($resp_cloaked)
        );
        $exh->print($repl->replace($resp));

        # keep count of lines
        $line_count++;
      }
    }

  } catch ($e) {
    $logger->error('Expect failed');
    $logger->debug('Failure reason is: %s', $e);
  }

  sleep($self->sleep) if $self->sleep;
  $exh->soft_close() if $exh;

  return map {
    CVSLogwatcher::File->new(file => $_, target => $self->target)
  } @files;
}

1;
