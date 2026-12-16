package Koha::Plugin::Com::LMSCloud::LatePaymentClaiming;

# Copyright 2026 (C) LMSCLoud GmbH
#
# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use base qw(Koha::Plugins::Base);
use utf8;
use JSON qw( decode_json encode_json );
use Try::Tiny;
use Cwd qw(abs_path);
use Data::Dumper;

use C4::Context;
use C4::Koha qw( GetAuthorisedValues );
use C4::Auth qw( get_template_and_user haspermission );

use Koha::Acquisition::Currencies;
use Koha::DateUtils qw( dt_from_string output_pref );
use Koha::Patrons;
use Koha::Account::DebitTypes;
use Koha::Patron::Restriction::Types;
use Koha::List::Patron qw( GetPatronLists );
use Koha::Patron::Attribute::Types;
use Koha::Patron::Categories;
use Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaimingConfiguration;
use Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaiming;
use Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::CheckExecution;
use Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::Compat;

our $VERSION = "1.3.4";
our $MINIMUM_VERSION = "22.11";

our $metadata = {
    name            => 'Gebührenmahnung',
    author          => 'LMSCloud GmbH',
    date_authored   => '2026-02-15',
    date_updated    => "2026-12-16",
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description     => 'Koha Plugin zur automatisierten Durchführung von Gebührenmahnungen anhand konfigurierbarer Benutzerselektionen und Aktionen für jede Mahnstufe',
};

sub new {
    my ( $class, $args ) = @_;

    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    my $self = $class->SUPER::new($args);

    return $self;
}

sub configure {
    my ( $self, $args ) = @_;
    my $cgi = $self->{'cgi'};
    
    if ( $cgi->request_method eq 'POST' && $cgi->param('save_general')  ) {
        $self->store_data(
            {
                batch_active                      => scalar $cgi->param('batch_active'),
                last_run                          => scalar $cgi->param('last_run'),
                execution_month_days              => scalar $cgi->param('execution_month_days') || '*',
                execution_monthes                 => scalar $cgi->param('execution_monthes') || '*',
                execution_weekdays                => scalar $cgi->param('execution_weekdays') || '*',
                execution_on_closing_days         => scalar $cgi->param('execution_on_closing_days') || 'yes',
                execution_on_closing_days_library => scalar $cgi->param('execution_on_closing_days_library'),
                account_balance_for_closing       => scalar $cgi->param('account_balance_for_closing') || '0.0',
                unban_actions                     => scalar $cgi->param('unban_actions') || '[]',
                do_automatic_close_on_payment     => (scalar $cgi->param('do_automatic_close_on_payment')) + 0,
            }
        );
    }
    
    my $template = $self->get_template({ file => 'configure.tt' });
    
    my $do = $cgi->param('do') || '';
    


    # get debit types
    my @debit_types = Koha::Account::DebitTypes->search_with_library_limits({ can_be_invoiced => 1, archived => 0 },{})->as_list;
    
    # get restriction types
    my @restriction_types = Koha::Patron::Restriction::Types->search()->as_list;

    # get the patron attributes list
    my @patron_attributes_values;
    my @patron_attributes_codes;
    my @search_attribute_values;
    my @search_attribute_codes;
    my $library_id = C4::Context->userenv ? C4::Context->userenv->{'branch'} : undef;
    my $patron_attribute_types = Koha::Patron::Attribute::Types->search_with_library_limits({}, {}, $library_id);
    my @patron_categories = Koha::Patron::Categories->search_with_library_limits({}, {order_by => ['description']})->as_list;
    while ( my $attr_type = $patron_attribute_types->next ) {
        my $options = $attr_type->authorised_value_category
            ? GetAuthorisedValues( $attr_type->authorised_value_category )
            : undef;

        my $category_code = $attr_type->category_code;
        my ( $category_lib ) = map {
            ( defined $category_code and $attr_type->category_code eq $category_code ) ? $attr_type->description : ()
        } @patron_categories;

        # the search filter may query any extended attribute, including repeatable and unique ones
        push @search_attribute_values,
            {
                attribute_code => $attr_type->code,
                options        => $options,
            };
        push @search_attribute_codes,
            {
                attribute_code => $attr_type->code,
                attribute_lib  => $attr_type->description,
                category_lib   => $category_lib,
                type           => $attr_type->authorised_value_category ? 'select' : 'text',
            };

        next if $attr_type->repeatable;
        next if $attr_type->unique_id; # Don't display patron attributes that must be unqiue

        push @patron_attributes_values,
            {
                attribute_code => $attr_type->code,
                options        => $options,
            };
        push @patron_attributes_codes,
            {
                attribute_code => $attr_type->code,
                attribute_lib  => $attr_type->description,
                category_lib   => $category_lib,
                type           => $attr_type->authorised_value_category ? 'select' : 'text',
            };
    }
        
    if ( $do eq 'edit' ) {
        my $action = $cgi->param('do');
        if ( $action && $action eq 'edit' ) {
            $template->param(
                action  => 'edit_config'
            );
        }
    }
        
    my $currency = Koha::Acquisition::Currencies->get_active;
    
    my $dbh = C4::Context->dbh;
    my $selectLetter = q{SELECT   code, module, name, GROUP_CONCAT(DISTINCT message_transport_type SEPARATOR ',') message_transport_type
                         FROM     letter
                         WHERE    module IN ('members')
                         GROUP BY code, module, name 
                         ORDER BY name};
    my $letters = $dbh->selectall_arrayref($selectLetter,{ Slice => {} });

    $template->param(
        last_upgraded                     => $self->retrieve_data('last_upgraded'),
        debit_types                       => \@debit_types,
        restriction_types                 => \@restriction_types,
        patron_attributes_codes           => \@patron_attributes_codes,
        patron_attributes_values          => \@patron_attributes_values,
        search_attribute_codes            => \@search_attribute_codes,
        search_attribute_values           => \@search_attribute_values,
        patron_lists                      => [ GetPatronLists() ],
        library_id                        => scalar $cgi->param('library_id'),
        category_id                       => scalar $cgi->param('category_id'),
        currency                          => ($currency) ? $currency->symbol : '',
        patronLetters                     => $letters,
        allPatronLetters                  => Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::Compat->patronLetters(),
        hasOverdueIssues                  => Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::Compat->hasTable('overdue_issues'),
        defaultStrings                    => {
                                               letter_charge_description => 'Benachrichtigungsgebühr für [% claim.level %]. Gebührenmahnung',
                                               letter_charge_note        => '[% claim.level %]. Gebührenmahnung vom [% today %]',
                                               fee_note                  => '[% claim.level %]. Gebührenmahnung vom [% today %]',
                                             },
    );
    
    my $config = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaimingConfiguration->new();
    
    $template->param(
        batch_active                      => $self->retrieve_data('batch_active') || 0,
        last_run                          => $self->retrieve_data('last_run'),
        execution_month_days              => $self->retrieve_data('execution_month_days') || '*',
        execution_monthes                 => $self->retrieve_data('execution_monthes') || '*',
        execution_weekdays                => $self->retrieve_data('execution_weekdays') || '*',
        execution_on_closing_days         => $self->retrieve_data('execution_on_closing_days') || 'yes',
        execution_on_closing_days_library => $self->retrieve_data('execution_on_closing_days_library'),
        account_balance_for_closing       => $self->retrieve_data('account_balance_for_closing') || '0.0',
        unban_actions                     => $self->scriptSafeJSON( $self->retrieve_data('unban_actions') || '[]' ),
        do_automatic_close_on_payment     => $self->retrieve_data('do_automatic_close_on_payment') + 0, 
        configurations                    => $config->getConfigurationList()
    );
    
    # $self->go_home() ;
    
    $self->output_html( $template->output() );
    exit;
}

# The stored JSON is printed into a <script> element of the configuration page. These characters
# only occur inside JSON strings, where the \u escapes mean the same, so nothing can end the script.
sub scriptSafeJSON {
    my ( $self, $json ) = @_;
    
    $json =~ s/</\\u003c/g;
    $json =~ s/>/\\u003e/g;
    $json =~ s/&/\\u0026/g;
    $json =~ s/\x{2028}/\\u2028/g;
    $json =~ s/\x{2029}/\\u2029/g;
    return $json;
}

sub cronjob_nightly {
    my ( $self ) = @_;
    
    my $batch_active = $self->retrieve_data('batch_active') || 0;
    return if ( !$batch_active );
    
    my $execution_month_days = $self->retrieve_data('execution_month_days') || '*';
    my $execution_monthes = $self->retrieve_data('execution_monthes') || '*';
    my $execution_weekdays = $self->retrieve_data('execution_weekdays') || '*';
    my $execution_on_closing_days = $self->retrieve_data('execution_on_closing_days');
    my $execution_on_closing_days_library = $self->retrieve_data('execution_on_closing_days_library');

    my $cron = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::CheckExecution->new();
    
    my $today = dt_from_string();    # Koha time zone, same as the stored last_run
    # Without a last run (never run, or reset in the settings) the last opening day
    # of the calendar is used, see getDefaultStartDate
    my $startdate = $cron->getDefaultStartDate($execution_on_closing_days,$execution_on_closing_days_library);
    my $lastrun = $self->retrieve_data('last_run');
    if ( $lastrun ) {
        my $lastrunDate = eval { dt_from_string($lastrun) };
        $startdate = $lastrunDate if ( $lastrunDate );
    }
    
    my $result = $cron->getNextDay(  
                        $execution_month_days,
                        $execution_monthes,
                        $execution_weekdays,
                        $startdate,
                        $execution_on_closing_days,
                        $execution_on_closing_days_library);
    if ( $result->{ok} ) {
        if ( $result->{next}->ymd('-') eq $today->ymd('-') ) {
            my $doClaim = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaiming->new();
            $doClaim->claimPatronsOfAllConfigurations();
            $self->store_data({ last_run => dt_from_string()->ymd('-') });
        }
    }
}

sub intranet_js {
    my ( $self ) = @_;
    
    my $user_id = C4::Context->userenv ? C4::Context->userenv->{'id'} : undef;
    my $canViewClaims = 0;
    if ( $user_id && haspermission($user_id, { plugins => 'tool' }) ) {
        $canViewClaims = 1;
    }
    
    my $intranetJSadd = q^
        <script>
        $(document).ready( function() {
            // message panel of the patron details page (#patron_messages) or of the checkout page (#circmessages)
            var msgPanel = $('#patron_messages.circmessage,#circmessages.circmessage').first();
            if ( msgPanel.length == 0 && $('body#circ_circulation').length > 0 ) {
                // Koha 25.11 prints an empty id for the message panel of the checkout page
                msgPanel = $('div.circmessage.attention,div.circmessage.warning').first();
            }
            if ( msgPanel.length > 0 ) {
                if ( $('input[name="borrowernumber"]').length > 0 ) {
                    var patron = $('input[name="borrowernumber"]').first().val();
                    if ( patron && patron.length > 0 ) {
                        $.ajax({
                            'dataType': 'json',
                            'type': 'GET',
                            'url': '/api/v1/contrib/latepaymentclaiming/late_payment_claims',
                            'data': { patron_id: patron, status: 'current', draw: 1 },
                            'success': function(result) {
                                // console.log(result);
                                if ( result && result.data && result.recordsTotal == 1 ) {
                                    var claimDate = result.data[0].creationdate;
                                    var level = result.data[0].level;
                                    
                                    if ( ! msgPanel.hasClass("attention") && ! msgPanel.hasClass("warning") ) {
                                        msgPanel.addClass("attention");
                                    }
                                    
                                    var listElem;
                                    var msgPanelHead = msgPanel.find("h3:contains('Attention'),h3:contains('Achtung')");
                                    if ( msgPanelHead.length > 0 ) {
                                        listElem = msgPanelHead.next('ul');
                                    }
                                    else {
                                        msgPanel.prepend('<h3>Achtung</h3><ul></ul>');
                                        msgPanelHead = msgPanel.find("h3:contains('Attention'),h3:contains('Achtung')");
                                        listElem = msgPanelHead.next('ul');
                                    }
                                    if ( listElem && listElem.length > 0 ) {
                                        listElem.prepend('<li class="charges blocker"><span class="circ-hlt">Gebührenmahnung:</span> ' + level + '. Gebührenmahnung (angemahnt seit ' + $date(claimDate) + ').^ . 
                                        ($canViewClaims ? q^ <a href="/cgi-bin/koha/plugins/run.pl?class=Koha%3A%3APlugin%3A%3ACom%3A%3ALMSCloud%3A%3ALatePaymentClaiming&method=tool&toolaction=currentClaims&status_filter=all&patron_id=' + patron + '">Zeige Mahnfall</a>^ : '') . q^</li>');
                                    }
                                }
                            }
                        });
                    }
                }
            }
        });
        </script>
    ^;
    return $intranetJSadd;
}

sub tool {
    my ( $self, $args ) = @_;

    my $cgi = $self->{'cgi'};
    
    my $toolaction = $cgi->param('toolaction');
    
    if ( $toolaction && $toolaction eq 'claimHistory' ) {
        $self->claimHistory();
    }
    elsif ( $toolaction && $toolaction eq 'currentClaims' ) {
        $self->currentClaims();
    }
    elsif ( $toolaction && $toolaction eq 'claimInteractive' ) {
        $self->claimInteractive();
    }
    else {
        my $template = $self->get_template({
            file => 'claimHistory.tt'
        });
        $self->output_html( $template->output );
    }
}

sub after_account_action {
    my ($self, $args) = @_;
    
    my $do_automatic_close_on_payment = ($self->retrieve_data('do_automatic_close_on_payment')) + 0;
    
    return if (! $do_automatic_close_on_payment);
    
    my $line;
    if ( exists($args->{payload}) && exists($args->{payload}->{line}) ) {
        $line = $args->{payload}->{line};
    }
    if ( exists($args->{action}) && $args->{action} eq "add_credit" ) {
        if ( $line && $line->borrowernumber ) {
            my $dbh = C4::Context->dbh;
            # only a claim that is still open or paused can be closed, a closed one must not be closed again
            my $claim = $dbh->selectrow_hashref("SELECT * FROM lmsc_late_payment_claim WHERE borrowernumber = ? AND state <> 'closed' ORDER BY id DESC LIMIT 1",undef,$line->borrowernumber);
            if ( $claim ) {
                my $patron  = Koha::Patrons->find( $line->borrowernumber );
                if ( $patron ) {
                    my $balance = $patron->account->balance;
                    $balance = 0.0 if (!defined $balance);
                    $balance += 0.0;
                    my $checkAmount = $self->retrieve_data('account_balance_for_closing') + 0.0;
                    if ( $balance <= $checkAmount ) {
                        # print STDERR "after_account_action: Patron ", $line->borrowernumber, " reached level to close claim\n";
                        
                        my $json = JSON->new->allow_nonref;
                        my $unbanJSON = $self->retrieve_data('unban_actions') || '[]';
                        my $unbanActions = $json->decode( $unbanJSON );
                        
                        my $claiming = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaiming->new();
                        $claiming->closePaidLatePaymentClaim($patron,$claim,$unbanActions);
                    }
                }
            }
        }
    }
}

sub claimHistory {
    my ($self, $args) = @_;

    my $cgi = $self->{cgi};
    my $template = $self->get_template({
        file => 'claimHistory.tt'
    });
    
    my $actionIdList = $cgi->param('actionIdList');
    if (!$actionIdList && $args && exists( $args->{actionIdList} ) ) {
        $actionIdList = $args->{actionIdList};
    }
    my $searchIDs = '';
    if ( $actionIdList ) {
        my @checkList = split(/,/,$actionIdList);
        foreach my $listEntry(@checkList) {
            if ( $listEntry !~ /^\s*([0-9]+)\s*-\s*([0-9]+)\s*$/ && $listEntry !~ /^\s*([0-9]+)\s*$/ ) {
                $actionIdList = '';
            }
        }
        $template->param(actionIdList => $actionIdList) if ( $actionIdList );
    }
    if ( $args && exists( $args->{actionIdCount} ) ) {
        $template->param(actionIdCount => $args->{actionIdCount})
    }
    
    my @branches = map { value => $_->branchcode, label => $_->branchname }, Koha::Libraries->search_filtered(Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::Compat->notMobileLibraries(), { order_by => 'branchname' })->as_list;
    my @categorylist = map { value => $_->categorycode, label => $_->description }, Koha::Patron::Categories->search({}, {order_by => ['description']})->as_list;
    
    $template->param( 
        action => 'list',
        branches => \@branches, 
        categorylist => \@categorylist
    );

    $self->output_html( $template->output );
    exit;
}

sub claimInteractive {
    my ($self, $args) = @_;

    my $cgi = $self->{cgi};
    my $countClaimsLimit = 100;
    
    my $start = $cgi->param('do') || '';
    
    my $template = $self->get_template({
        file => 'claimInteractive.tt'
    });
    
    $template->param( countClaimsLimit => $countClaimsLimit );
    
    if ( $start eq 'start' && $cgi->request_method eq 'POST' ) {
        # the claims selected in the list, at most $countClaimsLimit
        my @patronIds = grep { /^[0-9]+$/ } map { s/^\s+|\s+$//gr } split( /,/, scalar($cgi->param('patron_ids')) || '' );
        
        my $doClaim = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaiming->new();
        my $result = $doClaim->executeClaiming($countClaimsLimit,\@patronIds);
        
        if ( exists($result->{error}) ) {
            my $toClaim = $doClaim->getClaimCases();
            
            $template->param( 
                error => $result->{error},
                errorText => $result->{errorText},
                patronsToClaim => $toClaim
            );
        }
        elsif ( exists($result->{actionIdList}) ) {
            # A run of only some of the pending claims must not count as the run of the day,
            # otherwise the nightly job would not claim the remaining ones.
            if ( $result->{actionIdCount} >= $result->{pendingCount} ) {
                $self->store_data({ last_run => dt_from_string()->ymd('-') });
            }
            $self->claimHistory({ actionIdList => $result->{actionIdList}, actionIdCount => $result->{actionIdCount} });
            exit;
        }
    } else {
        my $doClaim = Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::LatePaymentClaiming->new();
        my $toClaim = $doClaim->getClaimCases();
        
        $template->param( 
            patronsToClaim => $toClaim
        );
    }
    
    $self->output_html( $template->output );
    exit;
}

sub currentClaims {
    my ($self, $args) = @_;

    my $cgi = $self->{cgi};
    
    my $status_filter = $cgi->param('status_filter') || '';
    my $patron_id = $cgi->param('patron_id') || '';
    
    $status_filter = 'open' if (! $status_filter );
    $status_filter = '' if ( $status_filter eq 'all' );
    
    my $template = $self->get_template({
        file => 'currentClaims.tt'
    });
    
    my @branches = map { value => $_->branchcode, label => $_->branchname }, Koha::Libraries->search_filtered(Koha::Plugin::Com::LMSCloud::LatePaymentClaiming::Compat->notMobileLibraries(), { order_by => 'branchname' })->as_list;
    my @categorylist = map { value => $_->categorycode, label => $_->description }, Koha::Patron::Categories->search({}, {order_by => ['description']})->as_list;
    
    # actions that can be performed when a claim is closed manually
    my @closingActions;
    # retrieve_data returns characters, not UTF-8 bytes, so do not use decode_json here
    my $unbanActions = eval { JSON->new->allow_nonref->decode( $self->retrieve_data('unban_actions') || '[]' ) };
    if ( ref($unbanActions) eq 'ARRAY' ) {
        @closingActions = grep { defined($_) && length($_) } map { ref($_) eq 'HASH' ? $_->{description} : undef } @$unbanActions;
    }
    
    $template->param( 
        status_filter => $status_filter,
        patron_id => $patron_id,
        unbanActions => \@closingActions,
        action => 'list',
        branches => \@branches, 
        categorylist => \@categorylist 
    );

    $self->output_html( $template->output );
    exit;
}

## This is the 'install' method. Any database tables or other setup that should
## be done when the plugin if first installed should be executed in this method.
## The installation method should always return true if the installation succeeded
## or false if it failed.
sub install {
    my ( $self, $args ) = @_;

    #    my $table = $self->get_qualified_table_name('configuration');
    #
    C4::Context->dbh->do(q{
        CREATE TABLE IF NOT EXISTS `lmsc_late_payment_claim` (
          `id` INT(11) NOT NULL AUTO_INCREMENT               COMMENT 'Unique identifier added by Koha',
          `borrowernumber` INT(11) NOT NULL                  COMMENT 'The user the late payment claim is for',
          `branchcode` VARCHAR(10) DEFAULT NULL              COMMENT 'Foreign key from the branches table, includes the code of the patron/borrower''s home branch',
          `categorycode` VARCHAR(10) DEFAULT NULL            COMMENT 'Foreign key from the categories table, includes the code of the patron category',
          `creationdate` DATE DEFAULT NULL                   COMMENT 'The date the late payment claim was created',
          `level` TINYINT UNSIGNED NOT NULL DEFAULT 0        COMMENT 'Late payment claim level starting with 1',
          `state` ENUM('open','paused','closed') 
                  NOT NULL default 'open'                    COMMENT 'Current status of the late payment claim case',
          `comment` mediumtext NOT NULL                      COMMENT 'Comment of the late payment claim case',
          PRIMARY KEY (`id`),
          KEY `lmsc_lpc_borrowernumber` (`borrowernumber`),
          KEY `lmsc_lpc_branchcode` (`branchcode`),
          KEY `lmsc_lpc_categorycode` (`categorycode`),
          CONSTRAINT `lmsc_lpcr_ibcfk_1` FOREIGN KEY (`branchcode`) REFERENCES `branches` (`branchcode`) ON DELETE CASCADE ON UPDATE CASCADE,
          CONSTRAINT `lmsc_lpcr_ibcfk_2` FOREIGN KEY (`categorycode`) REFERENCES `categories` (`categorycode`) ON DELETE CASCADE ON UPDATE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
    });
    
    C4::Context->dbh->do(q{
        CREATE TABLE IF NOT EXISTS `lmsc_late_payment_claim_history` (
          `id` int(11) NOT NULL AUTO_INCREMENT               COMMENT 'Unique identifier added by Koha',
          `claim_id` int(11) NOT NULL                        COMMENT 'Id of the late payment claim',
          `action` VARCHAR(20) NOT NULL                      COMMENT 'Action that was performed for the late payment claim case',
          `level` TINYINT UNSIGNED NOT NULL                  COMMENT 'Late payment claim level starting with 1',
          `comment` mediumtext NOT NULL                      COMMENT 'Comment of the late payment claim case',
          `amountoutstanding` DECIMAL(28,6) default NULL     COMMENT 'Outstanding fee at the time of the history entry',
          `patron_selections` mediumtext DEFAULT NULL        COMMENT 'Selection parameters applied to reach that level JSON format',
          `ban_actions` mediumtext NOT NULL                  COMMENT 'Ban actions performed at the level in JSON format',
          `timestamp` timestamp NOT NULL 
                      DEFAULT current_timestamp()            COMMENT 'The timestamp the action was performed',
          `manager_id` int(11) DEFAULT NULL                  COMMENT 'Staff member who performed the action (NULL if it was an automated action)',
          PRIMARY KEY (`id`),
          KEY `lmsc_lpch_claim_id` (`claim_id`,`timestamp`),
          KEY `lmsc_lpch_level` (`claim_id`,`level`),
          KEY `lmsc_lpch_action` (`claim_id`,`action`),
          CONSTRAINT `lmsc_lpch_ibcfk_1` FOREIGN KEY (`claim_id`) REFERENCES `lmsc_late_payment_claim` (`id`) ON DELETE CASCADE ON UPDATE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
    });
    
    
    C4::Context->dbh->do(q{
        CREATE TABLE IF NOT EXISTS `lmsc_late_payment_claim_rules` (
          `id` int(11) NOT NULL AUTO_INCREMENT               COMMENT 'Unique identifier added by Koha',
          `branchcode` VARCHAR(10) DEFAULT NULL              COMMENT 'Foreign key from the branches table, includes the code of the patron/borrower''s home branch',
          `categorycode` VARCHAR(10) DEFAULT NULL            COMMENT 'Foreign key from the categories table, includes the code of the patron category',
          `level` TINYINT UNSIGNED NOT NULL DEFAULT 0        COMMENT 'Late payment claim level starting with 1 (entry with 0 just for existence of a rule)',
          `outstanding_fee_limit` DECIMAL(28,6) default NULL COMMENT 'Fee limit that needs to be reached for this level',
          `patron_selections` mediumtext NOT NULL            COMMENT 'Selection parameters defined in JSON format',
          `ban_actions` mediumtext NOT NULL                  COMMENT 'Ban actions to perform in JSON format',
          PRIMARY KEY (`id`),
          UNIQUE KEY `lmsc_lpcr_uniq` (`branchcode`,`categorycode`,`level`),
          KEY `lmsc_lpcr_ibfk_1` (`branchcode`),
          KEY `lmsc_lpcr_ibfk_2` (`categorycode`),
          CONSTRAINT `lmsc_lpcr_ibfk_1` FOREIGN KEY (`branchcode`) REFERENCES `branches` (`branchcode`) ON DELETE CASCADE ON UPDATE CASCADE,
          CONSTRAINT `lmsc_lpcr_ibfk_2` FOREIGN KEY (`categorycode`) REFERENCES `categories` (`categorycode`) ON DELETE CASCADE ON UPDATE CASCADE
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
    });
    
    C4::Context->dbh->do(
                q{
                    INSERT IGNORE INTO account_debit_types ( code, description, can_be_invoiced, can_be_sold, default_amount, is_system )
                    VALUES ('LATE_PAYMENT_CLAIM', 'Gebührenmahnung', 1, 0, NULL, 1);
                }
            );

    C4::Context->dbh->do(
                q{
                    INSERT IGNORE INTO `letter`  (module, code, branchcode, name, is_html, title, content, message_transport_type, lang) VALUES
                    ('members','LATE_PAYMENT_CLAIM','','Mahnung offener Gebühren (Plugin)',1,'[% claim.level %]. Gebührenmahnung','[% USE KohaDates %]\r\n[% USE Price %]\r\n[% USE date %]\r\n[% calc = date.calc %]\r\n[% MACRO today_plus_days(days) BLOCK %][% td = calc.Today() %][% result = calc.Add_Delta_Days(td.0,td.1,td.2, days) %][% result.2 | format(\'%02d\') %].[% result.1 | format(\'%02d\') %].[% result.0 | format(\'%02d\') %][% END %]\r\n\r\n\r\n<!DOCTYPE html>\r\n<html>\r\n<head>\r\n	<title>[% claim.level %]. Gebührenmahnung</title>\r\n</head>\r\n<body dir=\"auto\" style=\"word-wrap: break-word; -webkit-nbsp-mode: space; line-break: after-white-space; font-family: Arial, sans-serif;\">\r\n<h2>[% branch.branchname | html %]</h2>\r\n<p>Telefon: [% branch.branchphone %]<br />\r\n    E-Mail: [% branch.branchreplyto %]</p>\r\n<br />\r\n    [% borrower.firstname | html %] [% borrower.surname | html %]<br />\r\n    Ausweis-Nummer: [% borrower.cardnumber | html %]<br />\r\n    Ausweis gültig bis: [% borrower.dateexpiry | $KohaDates %]\r\n    <br /><br />\r\n    [% today_plus_days(0) %]\r\n    <br /><br /><br />\r\n\r\n[% IF borrower.title == \"Herr\" %]\r\nSehr geehrter Herr [% borrower.surname | html %],\r\n[% ELSIF borrower.title == \"Herr Dr.\" %]\r\nSehr geehrter Herr Dr. [% borrower.surname | html %],\r\n[% ELSIF borrower.title == \"Frau Dr.\" %]\r\nSehr geehrter Herr Dr. [% borrower.surname | html %],\r\n[% ELSIF borrower.title == \"Frau\" %]\r\nSehr geehrte Frau [% borrower.surname | html %],\r\n[% ELSE %]\r\nGuten Tag [% borrower.title | html %] [% borrower.surname | html %],\r\n[% END %] <br /><br />\r\n\r\nwir möchten Sie darauf aufmerksam machen, dass für die oben genannte Ausweisnummer bei uns noch Gebühren in Höhe von <strong>[% borrower.account.balance | $Price %] Euro</strong> offen sind.<br /><br />\r\n\r\nFalls Sie Fragen bezüglich des Zustandekommens oder der Höhe dieser Gebühren haben, helfen wir Ihnen gerne persönlich, telefonisch oder per E-Mail (<a href=\"mailto:[% branch.branchemail | html %]\">[% branch.branchemail | html %]</a>) weiter.<br /><br />\r\n\r\nUm weitere kostenpflichtige Gebührenmahnungen zu vermeiden, bitten wir Sie, den ausstehenden Betrag <strong>bis zum [% today_plus_days(10) %]</strong> zu begleichen.<br /><br /><br />\r\n\r\nMit freundlichen Grüßen<br /><br />\r\nIhre [% branch.branchname | html %]\r\n\r\n<br /><br />\r\n[% FOREACH info IN branch.opac_info %][% info.content %][% END %]\r\n</body>\r\n</html>','email','default'),
                    ('members','LATE_PAYMENT_CLAIM','','Mahnung offener Gebühren (Plugin)',1,'[% claim.level %]. Gebührenmahnung','[% USE Price %]\r\n[% USE date %]\r\n[% calc = date.calc %]\r\n[% MACRO today_plus_days(days) BLOCK %][% td = calc.Today() %][% result = calc.Add_Delta_Days(td.0,td.1,td.2, days) %][% result.2 | format(\'%02d\') %].[% result.1 | format(\'%02d\') %].[% result.0 | format(\'%02d\') %][% END %]\r\n\r\n<div class=\"page-header\">\r\n    <!-- Hier evtl. Header(bild) einfügen (erscheint auf jeder Seite) -->\r\n    </div>\r\n    <div class=\"falzmarke\"></div>\r\n    \r\n    <table class=\"message\">\r\n    \r\n    <thead>\r\n      <tr>\r\n        <td>\r\n          <!--place holder for the fixed-position header-->\r\n          <div class=\"page-header-space\"></div>\r\n        </td>\r\n      </tr>\r\n    </thead>\r\n    \r\n    <tbody>\r\n        <tr>\r\n            <td colspan=\"2\" style=\"text-align:center;\">\r\n                <img src=\"https://sb-xy.lmscloud.net/webcustom/images/custom/Logo.png\" style=\"width:180px; float:right;margin-right: 10px;\"></img>\r\n            </td>\r\n        </tr>\r\n        <tr>\r\n            <td class=\"addresses\">\r\n                <div class=\"return_address\">[% branch.branchname | html %] · [% branch.branchaddress1 | html %] · [% branch.branchzip %] [% branch.branchcity | html %]</div>\r\n                <div class=\"address\">\r\n                    <br />[% borrower.title | html %]<br />\r\n                    [% borrower.firstname | html %] [% borrower.surname | html %]<br />\r\n                    [% borrower.address | html %] [% borrower.streetnumber | html %] [% borrower.address2 | html %]<br />\r\n                    [% borrower.zipcode | html %] [% borrower.city | html %]\r\n                </div>\r\n            </td>\r\n            <td class=\"library_info\">\r\n               [% branch.branchaddress1 | html %]<br />\r\n               [% branch.branchzip | html %] [% branch.branchcity | html %]<br />\r\n               Fax: [% branch.branchfax | html %]<br />\r\n               [% branch.branchreplyto | html %]<br />\r\n               \r\n                <p style=\"font-size: 11pt; margin: 0;\">Datum: [% today_plus_days(0) %]</p>\r\n            </td>\r\n        </tr>\r\n          \r\n        <tr>\r\n            <td colspan=\"2\">\r\n                <table style=\"width:100%\">\r\n                <tbody>\r\n                    <tr>\r\n                        <td class=\"topic\">Betreff</td>\r\n                        <td class=\"cardnumber\">Ausweis-Nr.</td>\r\n                        <td class=\"manager\"></td>\r\n                        <td class=\"date\">Datum</td>\r\n                    </tr>\r\n                    <tr>\r\n                        <td class=\"topictext\">[% claim.level | html %]. Gebührenmahnung</td>\r\n                        <td class=\"cardnumbertext\">[% borrower.cardnumber | html %]</td>\r\n                        <td class=\"managertext\"></td>\r\n                        <td class=\"datetext\">[% today_plus_days(0) %]</td>\r\n                    </tr>\r\n                </tbody>\r\n                </table>\r\n            </td>\r\n        </tr> \r\n          \r\n        <tr>\r\n            <td colspan=\"2\" class=\"content\">\r\n                <p>[% IF borrower.title == \"Herr\" %]\r\nSehr geehrter Herr [% borrower.surname | html %],\r\n[% ELSIF borrower.title == \"Herr Dr.\" %]\r\nSehr geehrter Herr Dr. [% borrower.surname | html %],\r\n[% ELSIF borrower.title == \"Frau Dr.\" %]\r\nSehr geehrter Herr Dr. [% borrower.surname | html %],\r\n[% ELSIF borrower.title == \"Frau\" %]\r\nSehr geehrte Frau [% borrower.surname | html %],\r\n[% ELSE %]\r\nGuten Tag [% borrower.title | html %] [% borrower.surname | html %],\r\n[% END %]</p>\r\n                <p>wir möchten Sie darauf aufmerksam machen, dass für die oben genannte Ausweisnummer bei uns noch Gebühren in Höhe von <strong>[% borrower.account.balance | $Price %] Euro</strong> offen sind.<br /><br />\r\nFalls Sie Fragen bezüglich des Zustandekommens oder der Höhe dieser Gebühren haben, helfen wir Ihnen gerne persönlich, telefonisch oder per E-Mail ([% branch.branchemail | html %]) weiter.<br /><br />\r\nUm weitere kostenpflichtige Gebührenmahnungen zu vermeiden, bitten wir Sie, den ausstehenden Betrag <strong>bis zum [% today_plus_days(10) %]</strong> zu begleichen.</p>\r\n    \r\n                <br />\r\n               Mit freundlichen Grüßen<br /><br />\r\n               Ihre [% branch.branchname | html %]\r\n            </td>\r\n        </tr>\r\n    </tbody>\r\n    \r\n    <tfoot>\r\n        <tr>\r\n            <td>\r\n                <!--place holder for the fixed-position footer-->\r\n                <div class=\"page-footer-space\"></div>\r\n            </td>\r\n        </tr>\r\n    </tfoot>\r\n    \r\n    </table>\r\n    \r\n    <div class=\"page-footer\">\r\n    </div>','print','default');
                }
            );

    my $dt = dt_from_string();
    $self->store_data( { last_upgraded => $dt->ymd('-') . ' ' . $dt->hms(':') } );
    
    return 1;
}

## This is the 'upgrade' method. It will be triggered when a newer version of a
## plugin is installed over an existing older version of a plugin
sub upgrade {
    my ( $self, $args ) = @_;

    my $dt = dt_from_string();
    $self->store_data( { last_upgraded => $dt->ymd('-') . ' ' . $dt->hms(':') } );

    return 1;
}

## This method will be run just before the plugin files are deleted
## when a plugin is uninstalled. It is good practice to clean up
## after ourselves!
sub uninstall() {
    my ( $self, $args ) = @_;

    C4::Context->dbh->do("DROP TABLE IF EXISTS `lmsc_late_payment_claim_history`");
    C4::Context->dbh->do("DROP TABLE IF EXISTS `lmsc_late_payment_claim_rules`");
    C4::Context->dbh->do("DROP TABLE IF EXISTS `lmsc_late_payment_claim`");
    
    return 1;
}

sub static_routes {
    my ( $self, $args ) = @_;

    my $spec_str = $self->mbf_read('staticapi.json');
    my $spec     = decode_json($spec_str);

    return $spec;
}

sub api_namespace {
    my ($self) = @_;

    return 'latepaymentclaiming';
}

sub api_routes {
    my ( $self, $args ) = @_;

    my $spec_dir = $self->mbf_dir();

    my $schema = JSON::Validator::Schema::OpenAPIv2->new;
    my $spec = $schema->resolve($spec_dir . '/openapi.yaml');

    return $self->_convert_refs_to_absolute($spec->data->{'paths'}, 'file://' . $spec_dir . '/');
}

sub _convert_refs_to_absolute {
    my ( $self, $hashref, $path_prefix ) = @_;

    foreach my $key (keys %{ $hashref }) {
        if ($key eq '$ref') {
            if ($hashref->{$key} =~ /^(\.\/)?openapi/) {
                $hashref->{$key} = $path_prefix . $hashref->{$key};
            }
        } elsif (ref $hashref->{$key} eq 'HASH' ) {
            $hashref->{$key} = $self->_convert_refs_to_absolute($hashref->{$key}, $path_prefix);
        } elsif (ref($hashref->{$key}) eq 'ARRAY') {
            $hashref->{$key} = $self->_convert_array_refs_to_absolute($hashref->{$key}, $path_prefix);
        }
    }
    return $hashref;
}

sub _convert_array_refs_to_absolute {
    my ( $self, $arrayref, $path_prefix ) = @_;

    my @res;
    foreach my $item (@{ $arrayref }) {
        if (ref($item) eq 'HASH') {
            $item = $self->_convert_refs_to_absolute($item, $path_prefix);
        } elsif (ref($item) eq 'ARRAY') {
            $item = $self->_convert_array_refs_to_absolute($item, $path_prefix);
        }
        push @res, $item;
    }
    return \@res;
}


1;
