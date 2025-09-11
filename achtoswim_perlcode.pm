package MoveOnusCreditsFromACHtoSWIM;

####################################################################################
#             MoveOnusCreditsFromACHtoSWIM.pm
#       Version 1.051 03/2020
 #      Version 1.04 11/2019
#
#     This script will take as input a DNA generated ACH file and pull out5 Onus Credits.
#     Credits will be searched for  "OAO EXT" Transactions
#     This can be easily modified to act on other types
#
#####################################################################################

use 5.016;

use warnings;
use strict;
use FTFCU::apwxvars;
use DBI;
use DateTime;
our $version = '1.051';
unless ( caller() ) { __PACKAGE__->run(); exit 0; }

sub new {
    my $class = shift;
    return bless {}, $class;
}

sub run {
    say "Job started at " . DateTime->now( time_zone => 'America/Los_Angeles' );
    say "-" x 35 . "\n";
    my $self = __PACKAGE__->new();
    $self->{newach_data} = [];
    $self->{all_onus_data}  = [];
    $self->{bad_desc}= []; # this will hold  descriptions of bad routing numbers we find
    $self->{entry_hash_cnt} = 0;
    $self->{total_credit} = 0;
    $self->{total_debit} = 0;
 
    return $self->exit_early('getApwxVars') unless $self->getApwxVars();
    return $self->exit_early('dbConnect')   unless $self->dbConnect();
    return $self->exit_early( 'prepareStatements', 1 )
      unless $self->prepareStatements();
    return $self->exit_early( 'parseACHFile', 1 ) unless $self->parseACHFile();
    
    return $self->exit_early( 'writeNewACHFile', 1 )
      unless $self->writeNewACHFile();
    return $self->exit_early( 'getSwimFileInfo', 1 )
      unless $self->getSwimFileInfo();
      return $self->exit_early( 'getholdbizdate', 1 )
      unless $self->getholdbizdate();
    return $self->exit_early( 'loopThroughOnUsDataCreateSWIMFileAndStageHolds',
        1 )
      unless $self->loopThroughOnUsDataCreateSWIMFileAndStageHolds();
       $self->{dbh}->commit;
    $self->disconnectDB();
    say "-" x 35;
    say "Job completed at "
      . DateTime->now( time_zone => 'America/Los_Angeles' );
    return 1;
}

sub parseACHFile {
    my $self = shift;
    my @current_batch;
    my @onus_data;
    my $current_batch_header;
    my $is_onus = 0;
    my $ftfcu_routenbr =    $self->{apwx}->{ARGV}->{FTFCU_ROUTENBR};
    open(my $achfile, "<", $self->{apwx}->{ARGV}->{INPUT_ACH_FILE_FULLPATH} ) or die " could not open ach file for reading";
    while ( my $line = <$achfile> ) {
        chomp $line;
        next unless $line;
        if ( $line =~ m/^101/ ) {    # file header
            $self->{file_header} = $line;
            next;
        }
        elsif ( $line =~ m/^9/ )
        { #  file control record ( file footer ) We can throw it away we will be building a new one
            last;    # end of file;
        }
        elsif ( $line =~ m/^8/ ) {    # batch control record ( bacth footer )
            if ( scalar @current_batch ) {
                    if (  ( $is_onus ) and scalar( @onus_data ) ) { 
                           my $last_line = pop @onus_data;    # remove the line from the end of the array
                           push @current_batch, $last_line;
                           @onus_data = ();     # clear out since we are in a new record
                           $is_onus   = 0;
                    }
                   push @{ $self->{newach_data} }, [@current_batch];   #making this annonmous, so we can reuse it
                   @current_batch = ();
            }
            next;
        }
        elsif ( $line =~ m/^5/ ) {     # batch header
            @current_batch = ($line);
            next;
        }
        elsif ( $line =~ m/^7/ ) {     # append record
            if ( !$is_onus ) {
                push @current_batch, $line;
            }
            elsif ( $line !~ m/EXT OAO/ ) { # filtering out non OAO credits. This could be changed if we decided to do more broader ach holds
                my $last_line = pop @onus_data;    # remove the line from the end of the array
                push @current_batch, $last_line;
                push @current_batch, $line;
                @onus_data = ();     # clear out since not from OAO
                $is_onus   = 0;
            }
            else {
                if ( $line =~ m/^705(.+)\d\d\d$is_onus/ )
                {                    # capturing the trailing string
                    my $description = $1;
                    $description =~ s/^\s+//;    # cleaning off leading spaces
                    my $length = length( $description ) >=128 ? 128 : length( $description );
                    $description= substr( $description, 0, $length );    # limit to 128 characters;
                    push @onus_data,$description;
                    push @{ $self->{all_onus_data} }, [@onus_data];
                    @onus_data = ();
                    $is_onus   = 0;
                }
            }
            next;
        }
        elsif ( $line =~ /^6/ ) {    # identify ACH detail records
            if ($is_onus)
            { # incase we did not have an append on the last onus. I do not think this will happen though
                  if (  ( $is_onus ) and scalar( @onus_data ) ) { 
                           my $last_line = pop @onus_data;    # remove the line from the end of the array
                           push @current_batch, $last_line;
                           @onus_data = ();     # clear out since we are in a new record
                           $is_onus   = 0;
                    }

            }
            if ( $line =~ m/^6[23]2$ftfcu_routenbr/ )   # our routing number is 321180379
            { 
                 my ( $rtnbr, $acctnbr, $achTc, $amt, $traceNbr, $sequencenbr,  $has_addenda ) = $self->parseAchDetailRecord($line);
                   $is_onus = $sequencenbr;
                 @onus_data =( $rtnbr, $acctnbr, $achTc, $amt, $traceNbr, $line );
                 next;
            }
            else {    # should not get here;
                push @current_batch, $line;
                next;
            }
        }
    }
    return 1;
}

sub loopThroughOnUsDataCreateSWIMFileAndStageHolds {
    my $self = shift;
    $self->subStarted( ( caller(0) )[3] );
    for my $data ( @{ $self->{all_onus_data} } ) {
        my $amount = sprintf( "%.2f", ( $data->[3] * .01 ) );
        if (
            $self->insertAchHold(
                {
                    acctnbr  => $data->[1],
                    amount   => $amount,
                    tracenbr => $data->[4]
                }
            )
          )
        {
            $self->{swimFileInfo}{glDrAmt}+=$data->[3]; 
            push @{ $self->{swm_lines} }, $self->createSWIMLine($data);
            $self->{swimFileInfo}{swimCt}++;
        }
        else {
            # this should not ever happen
            say "we could not stage hold for :" . $data->[1];
        }
    }
    $self->offsetGl();
    push @{ $self->{swm_lines} }, $self->{glCrLine};
    open( my $fhSwim, '>', $self->{apwx}->{ARGV}->{OUTPUT_SWIM_FILE_FULLPATH} )
      or die "Could not open SWIM file at "
      . $self->{apwx}->{ARGV}->{OUTPUT_SWIM_FILE_FULLPATH};

         print $fhSwim  join("\n",  @{ $self->{swm_lines}} ),"\n";

    close($fhSwim);
    return 1;
}

sub insertAchHold {
    my $self = shift;
    my $data = shift;
    eval {
        $self->{sth}{insertACHhold}->bind_param( ':ACCTNBR', $data->{acctnbr} );
        $self->{sth}{insertACHhold}->bind_param( ':AMOUNT',  $data->{amount} );
        $self->{sth}{insertACHhold}
          ->bind_param( ':REASON', $self->{apwx}->{ARGV}{REASONTYPE} );
        $self->{sth}{insertACHhold}
          ->bind_param( ':REASONTYPE', $self->{apwx}->{ARGV}{REASONTYPE} );
        $self->{sth}{insertACHhold}
          ->bind_param( ':TRACENBR', $data->{tracenbr} );
        $self->{sth}{insertACHhold}
          ->bind_param( ':HOLDDATE', $self->{holddate} );
        $self->{sth}{insertACHhold}
          ->bind_param( ':ACCTHOLDCD', $self->{apwx}->{ARGV}{HOLD_CODE} );
        $self->{sth}{insertACHhold}->execute();
        $self->{dbh}->commit;
    };
    warn( "could not insert hold for " . $data->{acctnbr} ) if $@;
    return 1;
}

sub createSWIMLine {
    my $self       = shift;
    my $data       = shift;
    my $cashBoxNbr = $self->{apwx}{ARGV}{CASH_BOX_NUMBER};
    my $amt        = $data->[3];

#my ( $self->{swimFileInfo}, $acctnbr, $amt, $achTc, $traceNbr, $cashBoxNbr ) = @_;
#($rtnbr, $acctnbr, $achTc, $amount, $traceNbr, $line, $description )
    my $osiTc = $self->{swimFileInfo}{achToDnaTc}{ $data->[2] }{osiTC};
    my $desc =$self->{swimFileInfo}{achToDnaTc}{ $data->[2] }{desc};
      #  $data->[6]
      #? $data->[6]
      #: $self->{swimFileInfo}{achToDnaTc}{ $data->[2] }{desc};
      #'%017s%-4s%010d%06s%8s%- 45s% 15s% 10s% 4s% 4s%- 4s%- 4s%- 4s% 10s%- 4s%- 4s%1s',
    my $line = sprintf(
        $self->{swimFileInfo}{swimFmt},
        $data->[1], $osiTc, $amt, '', $self->{swimFileInfo}{effDate},
        $desc, $data->[4], $cashBoxNbr, '', '',
        'EL', 'INTR', 'IMED', '', '', '', ''
    );
    return $line;

}

sub writeNewACHFile {
    my $self         = shift;
    $self->subStarted( ( caller(0) )[3] );
    my $newfile_data = $self->reBuildFile();
    my $new_ach_file = $self->{apwx}->{ARGV}->{OUTPUT_ACH_FILE_FULLPATH};
    open( my $new_ach, ">", $new_ach_file );
    print $new_ach join( "\n", @{$newfile_data} ), "\n";
    close $new_ach;
    return 1;

}

sub reBuildBatch {
    my $self               = shift;
    my $batch_data         = shift;
    my $controlnbr         = shift;
    my $batch_header       = shift @{$batch_data};
    my $service_class_code = substr( $batch_header, 1, 3 );
    my $company_id         = substr( $batch_header, 40, 9 );
    my $odfi               = substr( $batch_header, 79, 8 );
    my $entry_hash_total   = 0;
    my $debit_total        = 0;
    my $credit_total       = 0;
    my $total_record_cnt   = 0;
    my $new_number         = sprintf( "%07d", $controlnbr );
    $batch_header =~ s/\d\d\d\d\d\d\d$/$new_number/;
    my @newbatch = ($batch_header);

    for my $line ( @{$batch_data} ) {
        if ( $line =~ /^6/ ) {
            my ( $rtnbr, $acctnbr, $achTc, $amt, $traceNbr, $sequencenbr,
                $has_addenda )
              = $self->parseAchDetailRecord($line);
              my $rtnbr_no_checksum = substr($rtnbr, 0,8);
            $entry_hash_total += $rtnbr_no_checksum;
            if ( $achTc =~ m/\d2/ ) {    # this is a credit
                $credit_total += $amt;
           }
            elsif ( $achTc =~ m/\d7/ ) {    # this is a a debit
                $debit_total += $amt;
            }
        }
        $total_record_cnt++;
        push @newbatch, $line;
    }
    if ( !$total_record_cnt ) {
         return []; # empty array ref

    }
    my $message_auth_cd = " " x 18;         # empty string of nineteen spaces;
    my $reserved        = " " x 8;          # empty string of six spaces;
    my $entry_hash           = substr( $entry_hash_total, -10 );
        $self->{entry_hash_total} += $entry_hash;
    $self->{total_credit} += $credit_total;
    $self->{total_debit} += $debit_total;
    $self->{total_record_cnt} += $total_record_cnt;
    my $batch_control_footer = sprintf(
        "8%03d%06d%010d%012d%012d%9d%s%s%8d%07d",
        $service_class_code, $total_record_cnt, $entry_hash,
        $debit_total,        $credit_total,     $company_id,
        $message_auth_cd,    $reserved,         $odfi,
        $new_number
    );
    push @newbatch, $batch_control_footer;

    return [@newbatch];

}

sub reBuildFile {
    my $self             = shift;
    $self->subStarted( ( caller(0) )[3] );
    my $file_header      = $self->{file_header};
    my $ach_data         = $self->{newach_data};
    my $entry_hash_total = 0;
    my $debit_total      = 0;
    my $credit_total     = 0;
    my $total_record_cnt = 0;
    my $batch_cnt        = 0;
    my $line_cnt         = 1;                    # file control record ( footer)
    my @new_ach_file     = ($file_header);
    for my $batch_data ( @{$ach_data} ) {
        $batch_cnt++;
        my $batch_file = $self->reBuildBatch( $batch_data, $batch_cnt );
        if ( !scalar @{ $batch_file }  ) {
            $batch_cnt--;
            next;

            # if no records left in this batch;
        }

        push( @new_ach_file, @{ $batch_file } )
          ; # pushing the lines from the bacth file into our new array of file data

    }
    #       $self->{entry_hash_total} += $entry_hash;
    #$self->{total_credit} += $credit_total;
    #$self->{total_debit} += $debit_total;
    #$self->{total_record_cnt} += $total_record_cnt;
    my $entry_hash = substr(  $self->{entry_hash_total} , -10 );    # triming the left most digits off
    $line_cnt += scalar(@new_ach_file);
    my $mod = $line_cnt % 10;
    my $extralines = $mod ? (10 - $mod ) : 0;
    my $new_count= $line_cnt+$extralines;
    my $extra_row = '9' x 94;
    my $block_cnt           = int( $new_count/ 10 );
    my $reserved            = " " x 39;
    # 9000022000261000025562416088480000034444761000029506520
    my $file_control_footer = sprintf( "9%06d%06d%08d%010d%012d%012d%s",
        $batch_cnt, $block_cnt, $self->{total_record_cnt} , $entry_hash,
        $self->{total_debit}, $self->{total_credit} , $reserved );

    push @new_ach_file, $file_control_footer;
    my $cnt = $extralines;
    while ( $cnt > 0 ){
          # padding lines to make blcok_cnt divide evenly
          push @new_ach_file, $extra_row;
          $cnt --;
    }
    return [@new_ach_file];
}



sub parseAchDetailRecord {
    my $self         = shift;
    my $achDetailRec = shift;
    my $rtnbr        = substr $achDetailRec, 3, 9; # minus check digit
    my $acctnbr      = substr $achDetailRec, 12, 17;
    $acctnbr =~ s/\s//g;
    my $achTc = substr $achDetailRec, 1,  2;
    my $amt   = substr $achDetailRec, 29, 10;
    $amt =~ s/^0+//;
    my $tracenbr    = substr $achDetailRec, 79, 15;
    my $has_addenda = substr $achDetailRec, 78, 1;
    my $sequencenbr = substr $tracenbr,    -7;
    return ( $rtnbr, $acctnbr, $achTc, $amt, $tracenbr, $sequencenbr,
        $has_addenda );
}

sub offsetGl {
    my $self       = shift;
    $self->subStarted( ( caller(0) )[3] );
    my $cashboxnbr = $self->{apwx}{ARGV}{CASH_BOX_NUMBER};
    my $glnbr      = $self->{apwx}{ARGV}{GL_ACCTNBR};
    $self->{glCrLine} = sprintf(
        $self->{swimFileInfo}->{swimFmt},
        $glnbr,                           'GLD',
        $self->{swimFileInfo}->{glDrAmt}, '',
        $self->{swimFileInfo}->{effDate}, 'DNA ACh GL debit offset',
        '',                               $cashboxnbr,
        '',                               '',
        'EL',                             'INTR',
        'IMED',                           '',
        '',                               '',
        ''
    );
    return 1;
}

sub prepareStatements {
    my $self = shift;
    $self->subStarted( ( caller(0) )[3] );

    $self->{sth}{insertACHhold} = $self->{dbh}->prepare(
qq{ INSERT INTO olbachholdstaging ( acctnbr, amount, transdate, appliedyn, reason, reasontype, holddate, tracenbr, acctholdcd )
         values (:ACCTNBR, :AMOUNT, sysdate, 'N', :REASON, :REASONTYPE,to_date(:HOLDDATE, 'dd-mm-yy hh24:mi'), :TRACENBR, :ACCTHOLDCD )
         }
    );
    $self->{sth}{getholdbizday} =
      $self->{dbh}->prepare_cached(
q{ select to_char(osiupdate.FUNC_ADD_BUS_DAYS(sysdate, :DAYS ), 'dd-mm-yy') from dual   }
      );
   return 1;
}

sub getSwimFileInfo {
    my $self = shift;
$self->subStarted( ( caller(0) )[3] );
    my $effDate = $self->{apwx}->{ARGV}{EFFDATE};  # #yyyymmdd



    $self->{swimFileInfo} = {
        effDate  => $effDate,                            # $dt->ymd(),
     
        swimCt   => 0,
        extPmtCt => 0,
        rptFmt   => "%-25s%-30s%-15s%-15s%-25s%-100s",
        swimFmt =>
'%017s%-4s%010d%06s%8s%- 45s% 15s% 10s% 4s% 4s%- 4s%- 4s%- 4s% 10s%- 4s%- 4s%1s',
        glDrAmt    => 0,
        glCrAmt    => 0,
        extPmtAmt  => 0,
        achToDnaTc => {
            22 => { 'desc' => 'OAO External Transfer', 'osiTC' => 'DEPD', },
            32 => { 'desc' => 'OAO External Transfer', 'osiTC' => 'DEPD', },
        },
    };
    return 1;
}

sub validateRouteNumber {
    my $self=shift;
    my $rtnbr = shift;
        if ( $rtnbr !~ m/^\d+$/ ) {
               say "routing number must be all digits";
            return;

        }
    if ( length($rtnbr) !=  9) {
     say "routing number to short";
     return;
    }
    if ( !$self->isValidFedSymbol($rtnbr) ) {
         say "invalid fed district";
         return;
    }
       if ( !$self->validateRoutingNumberCheckSum($rtnbr) ) {
         say "invalid checksum";
         return;
    }
       return 1;

}
sub validateRoutingNumberCheckSum {
    my $self = shift;
my $rtnbr = shift;




my ( $a, $b, $c, $d, $e, $f,$g,$h, $i ) = split //, $rtnbr;

if (
(
( $a * 3 )
+
( $b * 7 )
+
( $c * 1 )
+
( $d * 3 )
+
( $e * 7 )
+
( $f * 1 )
+
( $g * 3 )
+
( $h * 7 )
+
( $i * 1 )
) % 10 ) {
 return 0;
} else {
return 1; # good number
} 
}

sub isValidFedSymbol {
    my $self= shift;
my $rtnbr = shift;
my $feddistrict = substr($rtnbr, 2 );
my @feddistricts =('01','02','03', '04', '05', '06','07','08','09', '10', '11', '12',
                   '21','22','23', '24', '25', '26','27','28','29', '20', '21', '22',
                   '31','32','33', '34', '35', '36','37','38','39', '30', '31', '32') ;

if ( grep $rtnbr, @feddistricts ) {
return 1;

}else {
return;
}
}

sub exit_early {
    my $self         = shift;
    my $sub          = shift;
    my $dbdisconnect = shift or 0;
    say "there was an issue running ", $sub;
    say 'Cleaning up and exiting';
    if ($dbdisconnect) {
         $self->{dbh}->rollback;
        $self->disconnectDB;
    }
}

sub getholdbizdate {
    my $self=shift;
    $self->subStarted( ( caller(0) )[3] );
    $self->{sth}{getholdbizday}->bind_param( ':DAYS',   $self->{apwx}->{ARGV}->{HOLD_LENGTH} );
    $self->{sth}{getholdbizday}->execute();
    ($self->{holddate}) = $self->{sth}{getholdbizday}->fetchrow_array();
    $self->{holddate} .= ' 16:00';
    return $self->{holddate};
}
sub dbConnect {
    my ($self) = @_;
    $self->subStarted( ( caller(0) )[3] );
    my $dsn      = 'dbi:Oracle';
    my $server   = $self->{apwx}->{ARGV}->{HOST};
    my $database = $self->{apwx}->{ARGV}->{SID};
    my $port     = $self->{apwx}->{ARGV}->{PORT} || 1521;
    my $user     = $self->{apwx}->{APWX_VARS}->{OSIUPDATE};
    my $pw       = $self->{apwx}->{APWX_VARS}->{OSIUPDATE_PW};

    $self->{dbh} = DBI->connect(
        $dsn . ':host=' . $server . ';sid=' . $database . ";port=" . $port,
        $user, $pw,
        { AutoCommit => 0, RaiseError => 1 }

    ) || die  "Unable to connect to Database: $database " . DBI->errstr() ;
    say "db handle created with AutoCommit off";
    return 1;
}

sub disconnectDB {
    my $self = shift;
    $self->subStarted( ( caller(0) )[3] );
    for my $handle_name ( keys %{ $self->{sth} } ) {
        say "disconnecting handle " . $handle_name
          if $self->{apwx}->{ARGV}{DEBUG};
        $self->{sth}{$handle_name}->finish;
    }
    return $self->{dbh}->disconnect();

}

sub getApwxVars {
    my $self = shift;
    my $apwx = FTFCU::apwxvars->new( 'OSIUPDATE', 'OSIUPDATE_PW', );
    $apwx->reset_IO;

    my %argsToCheck = (
        ARGV => {
            HOST             => { required  =>  1,  defined =>  1   },
            SID              => { required  =>  1,  defined =>  1   },
            PORT             => { defined => 1, allow => qr/^\d+$/, default => 1521 },
            INPUT_ACH_FILE_FULLPATH => { required => 1, defined => 1 }
            ,    # DNA ACH file input path and name
            OUTPUT_ACH_FILE_FULLPATH => { required => 1, defined => 1 }
            ,    # New ach path and name
            OUTPUT_SWIM_FILE_FULLPATH => { required => 1, defined => 1 }
            ,    # full path and name to new swim file
            GL_ACCTNBR => { required => 1, defined => 1 }
            ,    # GL number to use for offsets
            CASH_BOX_NUMBER => { required => 1, defined => 1 }
            ,    # Cash box to use for SWIM
            DEBUG => { required => 0, defined => 0 }

            ,    # Int n; activates DEBUG messages, limits
            REASONTYPE => { required => 0, defined => 1, default => 'OAO new member ACH hold', },
            HOLD_CODE   => { required => 0, defined => 1, default => 'AHLD', },
            HOLD_LENGTH => { required => 0, defined => 1, default => '4', },
            REPORT => { required=> 0 },
            REPORT_PATH => { required=> 0 },
            EFFDATE => { required => 1 }, # yyyymmdd
             FTFCU_ROUTENBR => { required => 0, defined => 0, default=>321180379}
        },
        APWX_VARS => {
            OSIUPDATE    => { required => 1, defined => 1 },
            OSIUPDATE_PW => { required => 1, defined => 1 },

        },
        ENV => {
            JOBID => {
                required => 1,
                defined  => 1,
            },
        }
    );
    $self->{apwx} = $apwx->validate_args( \%argsToCheck );
    say 'finishing sub ' . ( caller(0) )[3] if $self->{apwx}{ARGV}{DEBUG};
    return 1;
}

sub subStarted {
    my ( $self, $subname ) = @_;
    say 'now starting sub ' . $subname if $self->{apwx}{ARGV}{DEBUG};
}
1;
